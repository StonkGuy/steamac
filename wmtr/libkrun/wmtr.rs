// SPDX-License-Identifier: Apache-2.0

//! wmtr: a virtio-gpu context type that carries DXMT's winemetal unix calls from a guest process
//! to a host executor (libwmtr_host.dylib, loaded at runtime) that runs them against Metal.
//!
//! Guest protocol (see wmtr_vgpu.h): blobs are VIRTGPU_BLOB_MEM_HOST3D with blob_id = wmtr blob
//! number; this context backs each one with POSIX shared memory that is mapped both into the guest
//! (by the VMM's existing SHM blob path) and into this process for the executor. EXECBUFFER carries
//! 24-byte commands: RING (blob 0 is initialised: start the executor), KICK (wake it), WAIT (the
//! fence of this EXECBUFFER completes when the reply slot or event queue reaches `seq`). Every WAIT
//! of an EXECBUFFER applies to its fence; WAITs of an EXECBUFFER without a fence are dropped.
//!
//! Blob numbers are unique among live blobs. When the guest releases an arena blob, its
//! CTX_DETACH_RESOURCE reaches `detach` before RESOURCE_UNREF closes the descriptor. Detach forgets
//! the blob and replaces this context's shared-memory mapping with fresh anonymous memory, so the
//! shm pages can be freed after the VMM unmaps and unrefs it. The old address range stays reserved:
//! a later blob of the same size is mapped over it, otherwise it is kept until context teardown. The
//! released number can be created again. The client must release only idle arenas with no live ranges
//! or host buffers. Blob 0 is the ring and is never released before the executor is destroyed.
//!
//! Each (context, ring) is an in-order timeline for libkrun and the guest: signalling a fence
//! retires every earlier fence on its ring. Reply slots share rings (slot < 62 waits on ring
//! 1 + slot, events and slots >= 62 on ring 63, as the guest maps them), so fences on a ring
//! are completed strictly in FIFO order: a fence whose condition already holds waits behind an
//! earlier one that is still pending.
//!
//! The component only exists when STEAMAC_WMTR=1 and the library loads, so nothing changes for
//! guests that never ask for the capset.

use log::{error, info};
use std::collections::BTreeMap;
use std::collections::VecDeque;
use std::ffi::c_char;
use std::ffi::c_void;
use std::ffi::CString;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;

use crate::resource::RutabagaResource;
use crate::rutabaga_core::RutabagaComponent;
use crate::rutabaga_core::RutabagaContext;
use magma_gpu::util::Error as MagmaGpuError;
use magma_gpu::util::FromRawDescriptor;
use magma_gpu::util::Handle as MagmaGpuHandle;
use magma_gpu::util::OwnedDescriptor;
use magma_gpu::util::MAGMA_GPU_HANDLE_TYPE_MEM_SHM;

use crate::rutabaga_utils::*;
use crate::RutabagaHandle;

pub const RUTABAGA_CAPSET_WMTR: u32 = 30;

const WMTR_VGPU_RING: u32 = 1;
const WMTR_VGPU_KICK: u32 = 2;
const WMTR_VGPU_WAIT: u32 = 3;
const CMD_SIZE: usize = 24;
/// Blob ids are wmtr blob numbers 0..MAX_BLOBS (0 is the ring); only live ids must be unique.
const MAX_BLOBS: u64 = 1024;
const MAX_BLOBS_USIZE: usize = MAX_BLOBS as usize;
/// Largest blob, advertised to the guest as max_blob in the capset (below 4 GiB so
/// 32-bit byte sizes in wmtr_free_entry and WMTR_REF_ARENA never truncate to 0).
const MAX_BLOB_SIZE: u64 = (4u64 << 30) - 16384;

/// Version of the interface between this context and the host library: the exported functions
/// below and the layout of `WmtrHostOps`. The library reports its own from
/// `wmtr_host_abi_version()`; any other value (or a library without it) is refused. Bump it on
/// every change to either.
const WMTR_HOST_ABI_VERSION: u32 = 2;
/// Oldest library ABI accepted: ABI 2 only appends optional (nullable) ops to ABI 1.
const WMTR_HOST_ABI_MIN: u32 = 1;

/// Callbacks the context gives the executor (`struct wmtr_host_ops` in wmtr_host.h).
///
/// Contract for the library: callbacks may run on any executor or dispatch thread until
/// `wmtr_host_destroy` returns, and never after; `wmtr_host_destroy` stops and joins everything
/// that could call them. `wmtr_host_progress` must not call back into the ops, and `wake` must not
/// be called while holding a lock that `wmtr_host_progress` takes (`wake` calls it). The ring in
/// blob 0 and the `slot` passed to `wmtr_host_progress` come from the guest: the library checks
/// both (any slot value, ring contents changing at any time).
#[repr(C)]
struct WmtrHostOps {
    /// Host address and size of blob `blob` of this context, or null if it does not exist.
    blob_ptr: extern "C" fn(*mut c_void, u32, *mut u64) -> *mut c_void,
    /// A reply or event is published: re-check pending fences.
    wake: extern "C" fn(*mut c_void, u32),
    /// ABI 2, optional (None: the executor fails the call): view + CAMetalLayer for a window.
    create_view: Option<ViewCreate>,
    /// ABI 2, optional: release a view from `create_view`.
    release_view: Option<ViewRelease>,
    /// ABI 2, optional (None: the client path is kept): map a client path to a host path.
    map_path: Option<MapPath>,
}

type ViewCreate = extern "C" fn(*mut c_void, u64, *mut c_void, *mut u64) -> u64;
type ViewRelease = extern "C" fn(*mut c_void, u64);
type MapPath = extern "C" fn(*mut c_void, *const c_char, *mut c_char, u64) -> *const c_char;

type HostAbiVersion = unsafe extern "C" fn() -> u32;
type HostCreate = unsafe extern "C" fn(*mut c_void, *const WmtrHostOps, *mut c_void) -> *mut c_void;
type HostVoid = unsafe extern "C" fn(*mut c_void);
type HostProgress = unsafe extern "C" fn(*mut c_void, u32) -> u64;
/// `wmtr_layout(ring_bytes, data_offset, slots_offset, slot_size)`: the ring layout in blob 0.
type HostLayout = unsafe extern "C" fn(*mut u64, *mut u64, *mut u64, *mut u64);

#[derive(Clone, Copy)]
struct HostLib {
    create: HostCreate,
    kick: HostVoid,
    destroy: HostVoid,
    progress: HostProgress,
    /// Smallest blob 0 the executor accepts (its ring layout, from `wmtr_layout`).
    ring_bytes: u64,
    /// ABI 2 extension, from the library's own `wmtr_present_create_view`,
    /// `wmtr_present_release_view` and `wmtr_map_path`; None for an ABI 1 library or a missing one.
    create_view: Option<ViewCreate>,
    release_view: Option<ViewRelease>,
    map_path: Option<MapPath>,
}

unsafe impl Send for HostLib {}
unsafe impl Sync for HostLib {}

/// Binds the host API from `sym` (dlsym on the library `name`): every function must exist and
/// the library's ABI version must be WMTR_HOST_ABI_VERSION.
///
/// # Safety
/// Non-null results of `sym` must be the library's functions with the signatures above.
unsafe fn bind_host_lib(name: &str, sym: impl Fn(&str) -> *mut c_void) -> Option<HostLib> {
    let v = sym("wmtr_host_abi_version");
    if v.is_null() {
        error!("wmtr: {name} has no wmtr_host_abi_version (expected {WMTR_HOST_ABI_VERSION})");
        return None;
    }
    let version = std::mem::transmute::<*mut c_void, HostAbiVersion>(v)();
    if !(WMTR_HOST_ABI_MIN..=WMTR_HOST_ABI_VERSION).contains(&version) {
        error!("wmtr: {name} has host ABI {version}, expected {WMTR_HOST_ABI_MIN}..={WMTR_HOST_ABI_VERSION}");
        return None;
    }
    let (c, k, d, p, l) = (
        sym("wmtr_host_create"),
        sym("wmtr_host_kick"),
        sym("wmtr_host_destroy"),
        sym("wmtr_host_progress"),
        sym("wmtr_layout"),
    );
    if c.is_null() || k.is_null() || d.is_null() || p.is_null() || l.is_null() {
        error!("wmtr: {name} lacks the host API");
        return None;
    }
    let (mut ring_bytes, mut data, mut slots, mut slot) = (0, 0, 0, 0);
    std::mem::transmute::<*mut c_void, HostLayout>(l)(
        &mut ring_bytes,
        &mut data,
        &mut slots,
        &mut slot,
    );
    let opt = |s: &str| {
        if version >= 2 {
            Some(sym(s)).filter(|p| !p.is_null())
        } else {
            None
        }
    };
    Some(HostLib {
        ring_bytes,
        create_view: opt("wmtr_present_create_view")
            .map(|p| std::mem::transmute::<*mut c_void, ViewCreate>(p)),
        release_view: opt("wmtr_present_release_view")
            .map(|p| std::mem::transmute::<*mut c_void, ViewRelease>(p)),
        map_path: opt("wmtr_map_path").map(|p| std::mem::transmute::<*mut c_void, MapPath>(p)),
        create: std::mem::transmute::<*mut c_void, HostCreate>(c),
        kick: std::mem::transmute::<*mut c_void, HostVoid>(k),
        destroy: std::mem::transmute::<*mut c_void, HostVoid>(d),
        progress: std::mem::transmute::<*mut c_void, HostProgress>(p),
    })
}

fn load_host_lib() -> Option<HostLib> {
    let name = std::env::var("STEAMAC_WMTR_LIB").unwrap_or_else(|_| "libwmtr_host.dylib".into());
    let cname = CString::new(name.clone()).ok()?;
    // SAFETY: dlopen/dlsym on the executor library; bind_host_lib checks every symbol and the
    // ABI version before any other call.
    unsafe {
        let h = libc::dlopen(cname.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
        if h.is_null() {
            error!("wmtr: cannot load {name}");
            return None;
        }
        let lib = bind_host_lib(&name, |s| {
            let c = CString::new(s).unwrap();
            libc::dlsym(h, c.as_ptr())
        });
        if lib.is_none() {
            libc::dlclose(h);
        }
        lib
    }
}

/// The host library, loaded once per process (the device's config space and the rutabaga builder
/// must agree on whether the capset exists). None unless STEAMAC_WMTR=1 and the library loads.
fn host_lib() -> Option<HostLib> {
    if std::env::var("STEAMAC_WMTR").ok().as_deref() != Some("1") {
        return None;
    }
    static LIB: OnceLock<Option<HostLib>> = OnceLock::new();
    *LIB.get_or_init(load_host_lib)
}

/// Whether the wmtr capset is offered: the virtio-gpu device adds it to `num_capsets`.
pub fn enabled() -> bool {
    host_lib().is_some()
}

/// A fence on one ring's timeline; `wait` holds the (slot, seq) of every WAIT of its EXECBUFFER.
struct Waiter {
    fence: RutabagaFence,
    wait: Vec<(u32, u64)>,
}

fn ring_for_slot(slot: u32) -> usize {
    if slot < 62 {
        1 + slot as usize
    } else {
        63
    }
}

struct Waiters {
    rings: [VecDeque<Waiter>; 64],
    custom: BTreeMap<u8, VecDeque<Waiter>>,
}

impl Waiters {
    fn new() -> Self {
        Self {
            rings: std::array::from_fn(|_| VecDeque::new()),
            custom: BTreeMap::new(),
        }
    }
}

/// State shared with the executor's callbacks (which run on executor/dispatch threads).
struct Shared {
    lib: HostLib,
    blob_gens: Box<[AtomicU64; MAX_BLOBS_USIZE]>,
    blob_ptrs: Box<[AtomicUsize; MAX_BLOBS_USIZE]>,
    blob_sizes: Box<[AtomicU64; MAX_BLOBS_USIZE]>,
    /// Fences not yet completed, per ring, in submission order.
    waiters: Mutex<Waiters>,
    host: Mutex<usize>,
    fence_handler: RutabagaFenceHandler,
}

extern "C" fn cb_blob_ptr(ctx: *mut c_void, blob: u32, size: *mut u64) -> *mut c_void {
    // SAFETY: ctx is the Shared the context keeps alive until the executor is destroyed.
    let s = unsafe { &*(ctx as *const Shared) };
    match s.blob(blob) {
        Some((p, n)) => {
            // SAFETY: size points to the caller's u64.
            unsafe { *size = n };
            p as *mut c_void
        }
        None => std::ptr::null_mut(),
    }
}

extern "C" fn cb_wake(ctx: *mut c_void, slot: u32) {
    // SAFETY: as above.
    let s = unsafe { &*(ctx as *const Shared) };
    s.signal_ready_slot(slot);
}

impl Shared {
    /// Lock-free per-slot seqlock read so `(ptr, size)` can never tear across attach/detach.
    fn blob(&self, blob: u32) -> Option<(usize, u64)> {
        let idx = blob as usize;
        if idx >= MAX_BLOBS_USIZE {
            return None;
        }
        loop {
            let g1 = self.blob_gens[idx].load(Ordering::Acquire);
            if (g1 & 1) != 0 {
                std::hint::spin_loop();
                continue;
            }
            let ptr = self.blob_ptrs[idx].load(Ordering::Relaxed);
            let size = self.blob_sizes[idx].load(Ordering::Relaxed);
            std::sync::atomic::fence(Ordering::Acquire);
            let g2 = self.blob_gens[idx].load(Ordering::Relaxed);
            if g1 == g2 {
                return (ptr != 0 && size != 0).then_some((ptr, size));
            }
        }
    }

    fn blob_store(&self, blob: u32, ptr: usize, size: u64) {
        let idx = blob as usize;
        let g = self.blob_gens[idx].load(Ordering::Relaxed);
        self.blob_gens[idx].store(g.wrapping_add(1), Ordering::Relaxed);
        std::sync::atomic::fence(Ordering::SeqCst);
        self.blob_sizes[idx].store(size, Ordering::Relaxed);
        self.blob_ptrs[idx].store(ptr, Ordering::Relaxed);
        self.blob_gens[idx].store(g.wrapping_add(2), Ordering::Release);
    }

    /// The executor's progress on `slot`, 0 once teardown has begun. The handle lock is held
    /// across the call, so Drop cannot destroy the executor underneath it.
    fn progress(&self, slot: u32) -> u64 {
        let host = self.host.lock().unwrap();
        if *host == 0 {
            return 0;
        }
        // SAFETY: host is a live executor handle: Drop zeroes it under this lock before destroy.
        unsafe { (self.lib.progress)(*host as *mut c_void, slot) }
    }

    /// Drains ready fences from the head of `queue`, stopping at the first still pending.
    fn collect_ready(&self, queue: &mut VecDeque<Waiter>, out: &mut Vec<RutabagaFence>) {
        while let Some(w) = queue.front() {
            if !w.wait.iter().all(|&(slot, seq)| self.progress(slot) >= seq) {
                break;
            }
            out.push(queue.pop_front().unwrap().fence);
        }
    }

    fn collect_custom_ready(&self, waiters: &mut Waiters, out: &mut Vec<RutabagaFence>) {
        if waiters.custom.is_empty() {
            return;
        }
        let mut empty = Vec::new();
        for (&ring, queue) in &mut waiters.custom {
            self.collect_ready(queue, out);
            if queue.is_empty() {
                empty.push(ring);
            }
        }
        for ring in empty {
            waiters.custom.remove(&ring);
        }
    }

    /// A reply arrived on `slot`: collect ready fences under lock, signal outside.
    fn signal_ready_slot(&self, slot: u32) {
        if slot == u32::MAX {
            self.signal_ready();
            return;
        }
        let mut ready = Vec::new();
        {
            let mut waiters = self.waiters.lock().unwrap();
            let ring = ring_for_slot(slot);
            self.collect_ready(&mut waiters.rings[ring], &mut ready);
            if !waiters.rings[0].is_empty() {
                self.collect_ready(&mut waiters.rings[0], &mut ready);
            }
            // Compatibility for legacy guests waiting for slot 62/63 on ring 1+(slot%62).
            if slot == 62 || slot == 63 {
                let compat = 1 + (slot as usize % 62);
                if compat != ring && !waiters.rings[compat].is_empty() {
                    self.collect_ready(&mut waiters.rings[compat], &mut ready);
                }
            }
            self.collect_custom_ready(&mut waiters, &mut ready);
        }
        for fence in ready {
            self.fence_handler.call(fence);
        }
    }

    /// Re-check every ring (collect under lock, signal outside).
    fn signal_ready(&self) {
        let mut ready = Vec::new();
        {
            let mut waiters = self.waiters.lock().unwrap();
            for queue in &mut waiters.rings {
                self.collect_ready(queue, &mut ready);
            }
            self.collect_custom_ready(&mut waiters, &mut ready);
        }
        for fence in ready {
            self.fence_handler.call(fence);
        }
    }
}

pub struct WmtrContext {
    shared: Arc<Shared>,
    ops: Box<WmtrHostOps>,
    /// WAITs of the EXECBUFFER being submitted, for the fence created right after it.
    pending: Vec<(u32, u64)>,
    /// Every address range this context mapped (unmapped when the context goes).
    maps: Vec<(usize, u64)>,
    /// Detached VA slots overlaid with anonymous memory, reusable on future matching allocations.
    freed_maps: Vec<(usize, u64)>,
    /// resource id -> (blob number, address, size) of the arena blobs the guest still holds.
    resource_blobs: BTreeMap<u32, (u32, usize, u64)>,
}

// SAFETY: the raw pointers are only host addresses of mappings this context owns.
unsafe impl Send for WmtrContext {}

impl WmtrContext {
    fn host(&self) -> *mut c_void {
        *self.shared.host.lock().unwrap() as *mut c_void
    }
}

impl RutabagaContext for WmtrContext {
    fn context_create_blob(
        &mut self,
        resource_id: u32,
        resource_create_blob: ResourceCreateBlob,
        _iovec_opt: Option<Vec<RutabagaIovec>>,
        _handle_opt: Option<RutabagaHandle>,
    ) -> RutabagaResult<RutabagaResource> {
        // Checked before narrowing: blob_id is a u64 and 1 << 32 must not alias the ring (blob 0).
        let id = resource_create_blob.blob_id;
        let size = resource_create_blob.size;
        if id >= MAX_BLOBS || size == 0 || size > MAX_BLOB_SIZE {
            return Err(MagmaGpuError::WithContext("wmtr: bad blob").into());
        }
        let blob = id as u32;
        if self.shared.blob(blob).is_some() {
            return Err(MagmaGpuError::WithContext("wmtr: blob id in use").into());
        }
        let reuse = self
            .freed_maps
            .iter()
            .position(|&(_, sz)| sz == size)
            .map(|idx| self.freed_maps.swap_remove(idx));
        let name = CString::new(format!(
            "/wmtr.{}.{}.{}",
            std::process::id(),
            resource_id,
            blob
        ))
        .unwrap();
        // SAFETY: plain POSIX shm calls; every result is checked. Never munmap before Drop.
        let (fd, ptr, tracked_already) = unsafe {
            let fd = libc::shm_open(
                name.as_ptr(),
                libc::O_RDWR | libc::O_CREAT | libc::O_EXCL,
                0o600,
            );
            if fd < 0 {
                if let Some(slot) = reuse {
                    self.freed_maps.push(slot);
                }
                return Err(MagmaGpuError::WithContext("wmtr: shm_open failed").into());
            }
            libc::shm_unlink(name.as_ptr());
            if libc::ftruncate(fd, size as libc::off_t) != 0 {
                libc::close(fd);
                if let Some(slot) = reuse {
                    self.freed_maps.push(slot);
                }
                return Err(MagmaGpuError::WithContext("wmtr: ftruncate failed").into());
            }
            if let Some((va, _)) = reuse {
                let p = libc::mmap(
                    va as *mut c_void,
                    size as usize,
                    libc::PROT_READ | libc::PROT_WRITE,
                    libc::MAP_SHARED | libc::MAP_FIXED,
                    fd,
                    0,
                );
                if p != libc::MAP_FAILED {
                    (fd, p as usize, true)
                } else {
                    // Keep the existing anonymous overlay mapped in self.maps; allocate a fresh VA.
                    let p2 = libc::mmap(
                        std::ptr::null_mut(),
                        size as usize,
                        libc::PROT_READ | libc::PROT_WRITE,
                        libc::MAP_SHARED,
                        fd,
                        0,
                    );
                    if p2 == libc::MAP_FAILED {
                        libc::close(fd);
                        return Err(MagmaGpuError::WithContext("wmtr: mmap failed").into());
                    }
                    (fd, p2 as usize, false)
                }
            } else {
                let p = libc::mmap(
                    std::ptr::null_mut(),
                    size as usize,
                    libc::PROT_READ | libc::PROT_WRITE,
                    libc::MAP_SHARED,
                    fd,
                    0,
                );
                if p == libc::MAP_FAILED {
                    libc::close(fd);
                    return Err(MagmaGpuError::WithContext("wmtr: mmap failed").into());
                }
                (fd, p as usize, false)
            }
        };
        self.shared.blob_store(blob, ptr, size);
        if !tracked_already {
            self.maps.push((ptr, size));
        }
        self.resource_blobs.insert(resource_id, (blob, ptr, size));
        // SAFETY: fd is a fresh descriptor we own.
        let os_handle = unsafe { OwnedDescriptor::from_raw_descriptor(fd.into()) };
        Ok(RutabagaResource {
            resource_id,
            handle: Some(Arc::new(
                MagmaGpuHandle {
                    os_handle,
                    handle_type: MAGMA_GPU_HANDLE_TYPE_MEM_SHM,
                }
                .into(),
            )),
            blob: true,
            blob_mem: resource_create_blob.blob_mem,
            blob_flags: resource_create_blob.blob_flags,
            map_info: Some(RUTABAGA_MAP_CACHE_CACHED | RUTABAGA_MAP_ACCESS_RW),
            info_2d: None,
            info_3d: None,
            vulkan_info: None,
            backing_iovecs: None,
            component_mask: 1 << (RutabagaComponentType::Wmtr as u8),
            size,
            mapping: None,
        })
    }

    fn submit_cmd(
        &mut self,
        commands: &mut [u8],
        _fence_ids: &[u64],
        _shareable_fences: Vec<MagmaGpuHandle>,
    ) -> RutabagaResult<()> {
        // libkrun creates an EXECBUFFER's fence right after submitting it, also when the submit
        // failed: WAITs left from an EXECBUFFER without a fence, or from a refused one, must not
        // hold that fence or a later one.
        self.pending.clear();
        if commands.len() % CMD_SIZE != 0 {
            return Err(MagmaGpuError::WithContext("wmtr: partial command").into());
        }
        let result = self.run_commands(commands);
        if result.is_err() {
            self.pending.clear();
        }
        result
    }

    fn attach(&mut self, _resource: &mut RutabagaResource) {}

    /// The guest closed its last handle of a blob. The client only does that for an arena blob with
    /// no live range and no buffer left (an idle blob trimmed after a load peak), so the executor
    /// no longer needs it: forget the blob and drop this process's mapping of the shared memory.
    /// The VMM's unmap and unref that follow release the rest, so the pages leave the footprint.
    /// The address range is overlaid with fresh anonymous memory instead of unmapped: a guest that
    /// releases a blob it still uses gets zeros on the host side, never a fault in the executor.
    fn detach(&mut self, resource: &RutabagaResource) {
        let Some(&(blob, ptr, size)) = self.resource_blobs.get(&resource.resource_id) else {
            return;
        };
        if blob == 0 {
            return; // the ring lives as long as the executor
        }
        self.resource_blobs.remove(&resource.resource_id);
        if self.shared.blob(blob) == Some((ptr, size)) {
            self.shared.blob_store(blob, 0, 0);
        }
        // SAFETY: replaces this context's own mapping of the blob, which nothing else refers to.
        let p = unsafe {
            libc::mmap(
                ptr as *mut c_void,
                size as usize,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_ANON | libc::MAP_PRIVATE | libc::MAP_FIXED,
                -1,
                0,
            )
        };
        if p == libc::MAP_FAILED {
            error!("wmtr: cannot release blob {blob} ({size} bytes)");
        } else {
            self.freed_maps.push((ptr, size));
        }
    }

    fn context_create_fence(
        &mut self,
        fence: RutabagaFence,
    ) -> RutabagaResult<Option<MagmaGpuHandle>> {
        let wait = std::mem::take(&mut self.pending);
        // Enqueue and check under the waiter lock: the executor publishes progress before it
        // takes this lock in cb_wake, so a reply cannot slip between the push and the check.
        let mut ready = Vec::new();
        {
            let mut waiters = self.shared.waiters.lock().unwrap();
            let ring = fence.ring_idx as usize;
            if ring < 64 {
                let queue = &mut waiters.rings[ring];
                queue.push_back(Waiter { fence, wait });
                self.shared.collect_ready(queue, &mut ready);
            } else {
                let queue = waiters.custom.entry(fence.ring_idx).or_default();
                queue.push_back(Waiter { fence, wait });
                self.shared.collect_ready(queue, &mut ready);
                if queue.is_empty() {
                    waiters.custom.remove(&fence.ring_idx);
                }
            }
        }
        for fence in ready {
            self.shared.fence_handler.call(fence);
        }
        Ok(None)
    }

    fn component_type(&self) -> RutabagaComponentType {
        RutabagaComponentType::Wmtr
    }
}

impl WmtrContext {
    fn run_commands(&mut self, commands: &[u8]) -> RutabagaResult<()> {
        for c in commands.chunks_exact(CMD_SIZE) {
            let ty = u32::from_le_bytes(c[0..4].try_into().unwrap());
            let slot = u32::from_le_bytes(c[4..8].try_into().unwrap());
            let seq = u64::from_le_bytes(c[8..16].try_into().unwrap());
            match ty {
                WMTR_VGPU_RING => {
                    if !self.host().is_null() {
                        return Err(MagmaGpuError::WithContext("wmtr: ring already started").into());
                    }
                    let ring = match self.shared.blob(0) {
                        Some((p, n)) if n >= self.shared.lib.ring_bytes => p,
                        // the guest sizes blob 0; the executor reads and writes the ring at fixed
                        // offsets up to its layout, so a shorter blob never reaches it
                        Some(_) => {
                            return Err(
                                MagmaGpuError::WithContext("wmtr: ring blob too small").into()
                            )
                        }
                        None => return Err(MagmaGpuError::WithContext("wmtr: no ring blob").into()),
                    };
                    let ctx = Arc::as_ptr(&self.shared) as *mut c_void;
                    // SAFETY: ring is our mapping of blob 0; ops and ctx outlive the executor
                    // (destroyed in Drop before they are freed).
                    let h =
                        unsafe { (self.shared.lib.create)(ring as *mut c_void, &*self.ops, ctx) };
                    if h.is_null() {
                        return Err(
                            MagmaGpuError::WithContext("wmtr: executor start failed").into()
                        );
                    }
                    *self.shared.host.lock().unwrap() = h as usize;
                    // A reply published before the handle was stored read progress 0 in its
                    // wake: re-check the fences queued so far.
                    self.shared.signal_ready();
                }
                WMTR_VGPU_KICK => {
                    let h = self.host();
                    if !h.is_null() {
                        // SAFETY: live executor.
                        unsafe { (self.shared.lib.kick)(h) };
                    }
                }
                WMTR_VGPU_WAIT => self.pending.push((slot, seq)),
                _ => return Err(MagmaGpuError::WithContext("wmtr: unknown command").into()),
            }
        }
        Ok(())
    }
}

impl Drop for WmtrContext {
    fn drop(&mut self) {
        // Retire the handle under the lock first: a wake from an executor or dispatch thread
        // during destroy then sees 0 and never calls into the executor being freed.
        let h = std::mem::take(&mut *self.shared.host.lock().unwrap()) as *mut c_void;
        if !h.is_null() {
            // SAFETY: live executor, no longer reachable through `shared`. Once destroy returns
            // no callback runs (the WmtrHostOps contract), so `ops`, `shared` and the blob
            // mappings can be released below.
            unsafe { (self.shared.lib.destroy)(h) };
        }
        // complete anything still waiting (in ring order, outside the waiter lock) so guest pollers do not hang
        let mut remaining = Vec::new();
        {
            let mut waiters = self.shared.waiters.lock().unwrap();
            for queue in &mut waiters.rings {
                remaining.extend(queue.drain(..).map(|w| w.fence));
            }
            for queue in waiters.custom.values_mut() {
                remaining.extend(queue.drain(..).map(|w| w.fence));
            }
            waiters.custom.clear();
        }
        for fence in remaining {
            self.shared.fence_handler.call(fence);
        }
        for &(p, n) in &self.maps {
            // SAFETY: our own mappings.
            unsafe { libc::munmap(p as *mut c_void, n as usize) };
        }
    }
}

pub struct Wmtr {
    lib: HostLib,
    fence_handler: RutabagaFenceHandler,
}

impl Wmtr {
    /// Returns the component when STEAMAC_WMTR=1 and the host library loads.
    pub fn init(fence_handler: RutabagaFenceHandler) -> Option<Box<dyn RutabagaComponent>> {
        let lib = host_lib()?;
        info!("wmtr: context type enabled (capset {RUTABAGA_CAPSET_WMTR})");
        Some(Box::new(Wmtr { lib, fence_handler }))
    }
}

impl RutabagaComponent for Wmtr {
    fn get_capset_info(&self, _capset_id: u32) -> (u32, u32) {
        (1, 16)
    }

    fn get_capset(&self, _capset_id: u32, _version: u32) -> Vec<u8> {
        // struct wmtr_vgpu_caps { u32 version, page_size; u64 max_blob; }
        let mut v = Vec::with_capacity(16);
        v.extend_from_slice(&1u32.to_le_bytes());
        v.extend_from_slice(&16384u32.to_le_bytes());
        v.extend_from_slice(&MAX_BLOB_SIZE.to_le_bytes());
        v
    }

    fn create_fence(&mut self, fence: RutabagaFence) -> RutabagaResult<()> {
        self.fence_handler.call(fence);
        Ok(())
    }

    fn create_context(
        &self,
        _ctx_id: u32,
        _context_init: u32,
        _context_name: Option<&str>,
        fence_handler: RutabagaFenceHandler,
    ) -> RutabagaResult<Box<dyn RutabagaContext>> {
        Ok(Box::new(self.new_context(fence_handler)))
    }
}

impl Wmtr {
    fn new_context(&self, fence_handler: RutabagaFenceHandler) -> WmtrContext {
        let ops = Box::new(WmtrHostOps {
            blob_ptr: cb_blob_ptr,
            wake: cb_wake,
            create_view: self.lib.create_view,
            release_view: self.lib.release_view,
            map_path: self.lib.map_path,
        });
        WmtrContext {
            shared: Arc::new(Shared {
                lib: self.lib,
                blob_gens: Box::new([const { AtomicU64::new(0) }; MAX_BLOBS_USIZE]),
                blob_ptrs: Box::new([const { AtomicUsize::new(0) }; MAX_BLOBS_USIZE]),
                blob_sizes: Box::new([const { AtomicU64::new(0) }; MAX_BLOBS_USIZE]),
                waiters: Mutex::new(Waiters::new()),
                host: Mutex::new(0),
                fence_handler,
            }),
            ops,
            pending: Vec::new(),
            maps: Vec::new(),
            freed_maps: Vec::new(),
            resource_blobs: BTreeMap::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    //! The context against a stand-in executor (no Metal, no host library): blob 0 backs the ring,
    //! RING starts the executor, a WAIT fence completes exactly when the executor reports progress.
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct Fake {
        ops: *const WmtrHostOps,
        ctx: *mut c_void,
        ring: *mut c_void,
    }
    unsafe impl Send for Fake {}
    static FAKE: Mutex<Option<Fake>> = Mutex::new(None);
    /// done_seq per reply slot (0..64) and the event queue (64)
    static PROGRESS: [AtomicU64; 65] = [const { AtomicU64::new(0) }; 65];
    static KICKS: AtomicU64 = AtomicU64::new(0);
    /// set while the stand-in destroy runs; progress calls during it are counted in LATE
    static DESTROYING: AtomicU64 = AtomicU64::new(0);
    static LATE: AtomicU64 = AtomicU64::new(0);
    const SLOT: u32 = 5;
    /// The stand-in executor is process-global: tests that start it run one at a time.
    static SERIAL: Mutex<()> = Mutex::new(());

    fn serial() -> std::sync::MutexGuard<'static, ()> {
        let g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        for p in &PROGRESS {
            p.store(0, Ordering::SeqCst);
        }
        KICKS.store(0, Ordering::SeqCst);
        LATE.store(0, Ordering::SeqCst);
        g
    }

    /// The executor finishes the next call on `slot`: publish progress, then wake (its order).
    fn reply(slot: u32) {
        let (ops, ctx) = {
            let f = FAKE.lock().unwrap();
            let f = f.as_ref().unwrap();
            (f.ops, f.ctx)
        };
        PROGRESS[slot as usize].fetch_add(1, Ordering::SeqCst);
        // SAFETY: ops/ctx are the live context's, as for the real executor.
        unsafe { ((*ops).wake)(ctx, slot) };
    }

    unsafe extern "C" fn create(
        ring: *mut c_void,
        ops: *const WmtrHostOps,
        ctx: *mut c_void,
    ) -> *mut c_void {
        *FAKE.lock().unwrap() = Some(Fake { ops, ctx, ring });
        ring
    }
    /// One kick = one reply on SLOT: publish progress, then wake (the real executor's order).
    unsafe extern "C" fn kick(_h: *mut c_void) {
        KICKS.fetch_add(1, Ordering::SeqCst);
        reply(SLOT);
    }
    /// A dispatch thread still delivers a wake while the executor is being destroyed.
    unsafe extern "C" fn destroy(_h: *mut c_void) {
        DESTROYING.store(1, Ordering::SeqCst);
        let f = FAKE.lock().unwrap().take();
        if let Some(f) = f {
            ((*f.ops).wake)(f.ctx, SLOT);
        }
        DESTROYING.store(0, Ordering::SeqCst);
    }
    unsafe extern "C" fn progress(_h: *mut c_void, slot: u32) -> u64 {
        if DESTROYING.load(Ordering::SeqCst) != 0 {
            LATE.fetch_add(1, Ordering::SeqCst);
        }
        PROGRESS
            .get(slot as usize)
            .map_or(0, |p| p.load(Ordering::SeqCst))
    }

    fn component(done: Arc<Mutex<Vec<u64>>>) -> (Wmtr, RutabagaFenceHandler) {
        let handler = RutabagaFenceHandler::new(move |f: RutabagaFence| {
            done.lock().unwrap().push(f.fence_id)
        });
        let lib = HostLib {
            create,
            kick,
            destroy,
            progress,
            ring_bytes: 65536,
            create_view: None,
            release_view: None,
            map_path: None,
        };
        (
            Wmtr {
                lib,
                fence_handler: handler.clone(),
            },
            handler,
        )
    }

    fn cmd(ty: u32, slot: u32, seq: u64) -> Vec<u8> {
        let mut v = Vec::with_capacity(CMD_SIZE);
        v.extend_from_slice(&ty.to_le_bytes());
        v.extend_from_slice(&slot.to_le_bytes());
        v.extend_from_slice(&seq.to_le_bytes());
        v.extend_from_slice(&0u64.to_le_bytes());
        v
    }

    fn blob(id: u64, size: u64) -> ResourceCreateBlob {
        ResourceCreateBlob {
            blob_mem: 2,
            blob_flags: 3,
            blob_id: id,
            size,
        }
    }

    fn fence(id: u64, ring_idx: u8) -> RutabagaFence {
        RutabagaFence {
            flags: RUTABAGA_FLAG_INFO_RING_IDX,
            fence_id: id,
            ctx_id: 1,
            ring_idx,
        }
    }

    #[test]
    fn off_unless_enabled() {
        std::env::remove_var("STEAMAC_WMTR");
        assert!(!enabled());
        assert!(Wmtr::init(RutabagaFenceHandler::new(|_| {})).is_none());
    }

    #[test]
    fn wait_fence_completes_on_reply() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        assert_eq!(comp.get_capset(RUTABAGA_CAPSET_WMTR, 1).len(), 16);
        let mut ctx = comp
            .create_context(1, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();

        // the ring blob is shared memory the guest maps through the SHM handle
        let res = ctx
            .context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        let handle = res.handle.as_ref().unwrap().as_mesa_handle().unwrap();
        assert_eq!(handle.handle_type, MAGMA_GPU_HANDLE_TYPE_MEM_SHM);
        assert_eq!(res.size, 65536);

        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();
        assert!(FAKE
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|f| !f.ring.is_null()));

        // WAIT slot 5 seq 1 (ring 6) before any reply: the fence stays pending
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(77, 6)).unwrap();
        assert!(
            done.lock().unwrap().is_empty(),
            "fence completed before the reply"
        );

        // the reply completes it
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_KICK, 0, 0), &[], Vec::new())
            .unwrap();
        assert_eq!(*done.lock().unwrap(), vec![77]);

        // a WAIT already satisfied completes at once
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(78, 6)).unwrap();
        // a fence on a ring without a WAIT completes at once
        ctx.context_create_fence(fence(79, 0)).unwrap();
        assert_eq!(*done.lock().unwrap(), vec![77, 78, 79]);

        // a WAIT that never gets its reply is completed when the context goes away
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 100), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(80, 6)).unwrap();
        assert_eq!(done.lock().unwrap().len(), 3);
        drop(ctx);
        assert_eq!(*done.lock().unwrap(), vec![77, 78, 79, 80]);
        assert!(FAKE.lock().unwrap().is_none(), "executor not destroyed");
        assert_eq!(KICKS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn rejects_malformed_requests() {
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp
            .create_context(2, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        assert!(ctx.context_create_blob(1, blob(0, 0), None, None).is_err());
        assert!(ctx
            .context_create_blob(1, blob(1024, 4096), None, None)
            .is_err());
        assert!(ctx
            .context_create_blob(1, blob(1, MAX_BLOB_SIZE + 1), None, None)
            .is_err());
        // RING before blob 0 exists, then an unknown command
        assert!(ctx
            .submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .is_err());
        assert!(ctx.submit_cmd(&mut cmd(9, 0, 0), &[], Vec::new()).is_err());
        // KICK without an executor is ignored
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_KICK, 0, 0), &[], Vec::new())
            .unwrap();
        // a command cut short is refused, not silently dropped
        let mut partial = cmd(WMTR_VGPU_KICK, 0, 0);
        partial.extend_from_slice(&[0; 8]);
        assert!(ctx.submit_cmd(&mut partial, &[], Vec::new()).is_err());
    }

    unsafe extern "C" fn layout(ring: *mut u64, data: *mut u64, slots: *mut u64, slot: *mut u64) {
        (*ring, *data, *slots, *slot) = (65536, 4096, 32768, 512);
    }

    unsafe extern "C" fn abi_current() -> u32 {
        WMTR_HOST_ABI_VERSION
    }
    extern "C" fn view_create(
        _c: *mut c_void,
        _hwnd: u64,
        _dev: *mut c_void,
        _layer: *mut u64,
    ) -> u64 {
        1
    }
    extern "C" fn view_release(_c: *mut c_void, _view: u64) {}
    unsafe extern "C" fn abi_v1() -> u32 {
        WMTR_HOST_ABI_MIN
    }
    unsafe extern "C" fn abi_next() -> u32 {
        WMTR_HOST_ABI_VERSION + 1
    }

    /// Teardown retires the executor handle before destroying it: a wake that arrives during
    /// wmtr_host_destroy must not reach wmtr_host_progress with the handle being freed.
    #[test]
    fn teardown_retires_handle_before_destroy() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        let mut ctx = comp
            .create_context(4, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(40, 6)).unwrap();
        assert!(done.lock().unwrap().is_empty());
        drop(ctx);
        assert_eq!(
            LATE.load(Ordering::SeqCst),
            0,
            "progress called during destroy"
        );
        assert!(FAKE.lock().unwrap().is_none(), "executor not destroyed");
        assert_eq!(*done.lock().unwrap(), vec![40]);
    }

    /// The library is used only if it reports this ABI version and exports the whole API.
    #[test]
    fn host_lib_abi_version_checked() {
        let table = |abi: Option<HostAbiVersion>, with_progress: bool, with_layout: bool| {
            move |s: &str| -> *mut c_void {
                match s {
                    "wmtr_host_abi_version" => {
                        abi.map_or(std::ptr::null_mut(), |f| f as *mut c_void)
                    }
                    "wmtr_host_create" => create as *mut c_void,
                    "wmtr_host_kick" => kick as *mut c_void,
                    "wmtr_host_destroy" => destroy as *mut c_void,
                    "wmtr_host_progress" if with_progress => progress as *mut c_void,
                    "wmtr_layout" if with_layout => layout as *mut c_void,
                    "wmtr_present_create_view" => view_create as *mut c_void,
                    "wmtr_present_release_view" => view_release as *mut c_void,
                    _ => std::ptr::null_mut(),
                }
            }
        };
        // SAFETY: the table holds this module's stand-in functions with the right signatures.
        unsafe {
            let lib = bind_host_lib("test", table(Some(abi_current), true, true));
            assert_eq!(lib.map(|l| l.ring_bytes), Some(65536));
            assert!(
                bind_host_lib("test", table(None, true, true)).is_none(),
                "unversioned library"
            );
            assert!(
                bind_host_lib("test", table(Some(abi_next), true, true)).is_none(),
                "other ABI"
            );
            assert!(
                bind_host_lib("test", table(Some(abi_current), false, true)).is_none(),
                "partial API"
            );
            assert!(
                bind_host_lib("test", table(Some(abi_current), true, false)).is_none(),
                "no ring layout"
            );
            // ABI 2 binds the optional ops the library exports and leaves the missing one None
            let l = lib.unwrap();
            assert!(l.create_view.is_some() && l.release_view.is_some() && l.map_path.is_none());
            // an ABI 1 library stays accepted and gets no ABI 2 ops, even if it has the symbols
            let l = bind_host_lib("test", table(Some(abi_v1), true, true)).expect("ABI 1");
            assert!(l.create_view.is_none() && l.release_view.is_none() && l.map_path.is_none());
        }
        // ABI 2 appends three nullable callbacks to ABI 1's two (struct wmtr_host_ops order)
        assert_eq!(
            std::mem::size_of::<WmtrHostOps>(),
            5 * std::mem::size_of::<usize>()
        );
        assert_eq!(
            std::mem::offset_of!(WmtrHostOps, create_view),
            2 * std::mem::size_of::<usize>()
        );
    }

    /// Each blob id is created once and only below MAX_BLOBS: a reused id or one that truncates to
    /// a smaller u32 (1 << 32 would alias the ring) is rejected and leaves the existing blob alone.
    #[test]
    fn blob_ids_are_unique_and_in_range() {
        // resource ids differ from the other tests' (shm names are per pid/resource/blob)
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        ctx.context_create_blob(11, blob(0, 65536), None, None)
            .unwrap();
        let ring = ctx.shared.blob(0).unwrap();
        assert!(ctx
            .context_create_blob(12, blob(0, 65536), None, None)
            .is_err());
        assert!(ctx
            .context_create_blob(13, blob(1 << 32, 4096), None, None)
            .is_err());
        assert!(ctx
            .context_create_blob(14, blob(u64::MAX, 4096), None, None)
            .is_err());
        assert_eq!(ctx.shared.blob(0).unwrap(), ring);
        assert_eq!(ctx.maps.len(), 1);
        // the last valid id works; the guest is told the size limit
        ctx.context_create_blob(15, blob(MAX_BLOBS - 1, 4096), None, None)
            .unwrap();
        let caps = comp.get_capset(RUTABAGA_CAPSET_WMTR, 1);
        assert_eq!(
            u64::from_le_bytes(caps[8..16].try_into().unwrap()),
            MAX_BLOB_SIZE
        );
    }

    fn footprint() -> u64 {
        // SAFETY: an all-zero rusage_info_v2 is a valid out-parameter.
        let mut usage: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
        // SAFETY: usage has the type and size written by RUSAGE_INFO_V2.
        let rc = unsafe {
            libc::proc_pid_rusage(
                std::process::id() as i32,
                libc::RUSAGE_INFO_V2,
                &mut usage as *mut _ as *mut libc::rusage_info_t,
            )
        };
        assert_eq!(rc, 0);
        usage.ri_phys_footprint
    }

    fn resolve(ctx: &WmtrContext, blob: u32) -> (*mut u8, u64) {
        let mut size = 0;
        let ptr = cb_blob_ptr(Arc::as_ptr(&ctx.shared) as *mut c_void, blob, &mut size);
        (ptr as *mut u8, size)
    }

    /// Detach removes the executor's mapping of the shm object; unref drops the last descriptor.
    /// The physical pages must then leave the footprint, without waiting for context teardown.
    #[test]
    fn detach_releases_the_blob_memory() {
        let _serial = serial();
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        let size = 64 << 20;
        let resource = ctx
            .context_create_blob(81, blob(3, size), None, None)
            .unwrap();
        let (ptr, bytes) = resolve(&ctx, 3);
        assert!(!ptr.is_null());
        assert_eq!(bytes, size);
        // SAFETY: ptr is the context's writable mapping of size bytes.
        unsafe { std::ptr::write_bytes(ptr, 0x5a, size as usize) };
        let before = footprint();
        ctx.detach(&resource);
        drop(resource); // the VMM's unref closes its descriptor
        let after = footprint();
        assert!(
            before >= after + size * 9 / 10,
            "footprint {} -> {} MiB after releasing a {} MiB blob",
            before >> 20,
            after >> 20,
            size >> 20
        );
    }

    /// Stale executor addresses remain readable and writable, but resolve no longer finds the blob.
    #[test]
    fn detach_stops_resolving_and_reserves_address() {
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        let resource = ctx
            .context_create_blob(82, blob(4, 16384), None, None)
            .unwrap();
        let (ptr, size) = resolve(&ctx, 4);
        // SAFETY: ptr is our writable mapping of size bytes.
        unsafe { std::ptr::write_bytes(ptr, 0x5a, size as usize) };
        ctx.detach(&resource);
        assert!(resolve(&ctx, 4).0.is_null(), "released blob still resolves");
        assert_eq!(
            ctx.maps,
            vec![(ptr as usize, size)],
            "address range must stay reserved"
        );
        // SAFETY: detach keeps the range mapped as fresh anonymous memory until context teardown.
        unsafe {
            assert!(std::slice::from_raw_parts(ptr, size as usize)
                .iter()
                .all(|&b| b == 0));
            ptr.write_volatile(0xa5);
            assert_eq!(ptr.read_volatile(), 0xa5);
        }
        ctx.detach(&resource); // repeated detach is harmless
    }

    #[test]
    fn released_blob_number_can_be_created_again() {
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        let resource = ctx
            .context_create_blob(83, blob(5, 16384), None, None)
            .unwrap();
        let old = resolve(&ctx, 5);
        ctx.detach(&resource);
        drop(resource);
        let again = ctx
            .context_create_blob(84, blob(5, 32768), None, None)
            .unwrap();
        let current = resolve(&ctx, 5);
        assert!(!current.0.is_null());
        assert_ne!(current.0, old.0, "old range must stay reserved");
        assert_eq!(current.1, 32768);
        assert!(
            ctx.context_create_blob(85, blob(5, 16384), None, None)
                .is_err(),
            "live duplicate"
        );
        ctx.detach(&again);
        assert!(resolve(&ctx, 5).0.is_null());
    }

    #[test]
    fn ring_survives_detach() {
        let _serial = serial();
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        let ring = ctx
            .context_create_blob(86, blob(0, 65536), None, None)
            .unwrap();
        let original = resolve(&ctx, 0);
        // SAFETY: blob 0 is a writable mapping of 65536 bytes.
        unsafe { original.0.write_volatile(0x5a) };
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();
        ctx.detach(&ring);
        drop(ring);
        assert_eq!(resolve(&ctx, 0), original);
        // SAFETY: the ring mapping survives detach and unref until the executor is destroyed.
        unsafe { assert_eq!(original.0.read_volatile(), 0x5a) };
        assert!(ctx
            .context_create_blob(87, blob(0, 65536), None, None)
            .is_err());
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_KICK, 0, 0), &[], Vec::new())
            .unwrap();
        assert_eq!(KICKS.load(Ordering::SeqCst), 1);
        drop(ctx);
        assert!(FAKE.lock().unwrap().is_none());
    }

    /// RING on a blob 0 smaller than the executor's ring layout is refused before the executor is
    /// created: it reads and writes the ring at fixed offsets up to that size.
    #[test]
    fn short_ring_is_refused() {
        let _serial = serial();
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp
            .create_context(5, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(51, blob(0, 16384), None, None)
            .unwrap();
        assert!(ctx
            .submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .is_err());
        assert!(
            FAKE.lock().unwrap().is_none(),
            "executor started on a short ring"
        );
        drop(ctx);
    }

    /// Slots 0 and 62 share ring 1. A ring is an in-order timeline, so a satisfied WAIT (and a
    /// fence without one) must not complete ahead of an earlier fence that is still pending:
    /// signalling it would retire the pending one before its reply exists.
    #[test]
    fn shared_ring_completes_in_order() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        let mut ctx = comp
            .create_context(3, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();

        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 0, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(10, 1)).unwrap();
        // slot 62 seq 0 already holds, but ring 1 still has fence 10 pending
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 62, 0), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(11, 1)).unwrap();
        ctx.context_create_fence(fence(12, 1)).unwrap();
        // the event queue and slots >= 64 share ring 63 the same way
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 64, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(20, 63)).unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 70, 0), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(21, 63)).unwrap();
        // another ring is independent
        ctx.context_create_fence(fence(30, 2)).unwrap();
        assert_eq!(*done.lock().unwrap(), vec![30]);

        // a reply on another slot of the ring changes nothing
        reply(62);
        assert_eq!(*done.lock().unwrap(), vec![30]);
        reply(0);
        assert_eq!(*done.lock().unwrap(), vec![30, 10, 11, 12]);
        reply(64);
        assert_eq!(*done.lock().unwrap(), vec![30, 10, 11, 12, 20, 21]);
        drop(ctx);
    }

    /// Every WAIT of an EXECBUFFER holds its fence (slots 0 and 62 both map to ring 1): the second
    /// must not replace the first, or the fence completes before slot 0 has replied.
    #[test]
    fn all_waits_of_an_execbuffer_hold_its_fence() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        let mut ctx = comp
            .create_context(6, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();

        let mut both = cmd(WMTR_VGPU_WAIT, 0, 1);
        both.extend(cmd(WMTR_VGPU_WAIT, 62, 1));
        ctx.submit_cmd(&mut both, &[], Vec::new()).unwrap();
        ctx.context_create_fence(fence(60, 1)).unwrap();
        reply(62);
        assert!(
            done.lock().unwrap().is_empty(),
            "fence completed before slot 0 replied"
        );
        reply(0);
        assert_eq!(*done.lock().unwrap(), vec![60]);
        drop(ctx);
    }

    /// WAITs belong to the fence of their own EXECBUFFER: those of an EXECBUFFER without a fence,
    /// or of one that was refused (libkrun still creates its fence), hold no later fence.
    #[test]
    fn waits_do_not_outlive_their_execbuffer() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        let mut ctx = comp
            .create_context(7, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();

        // no fence for this one
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 100), &[], Vec::new())
            .unwrap();
        ctx.submit_cmd(&mut Vec::new(), &[], Vec::new()).unwrap();
        ctx.context_create_fence(fence(70, 6)).unwrap();
        // refused after its WAIT
        let mut refused = cmd(WMTR_VGPU_WAIT, SLOT, 100);
        refused.extend(cmd(9, 0, 0));
        assert!(ctx.submit_cmd(&mut refused, &[], Vec::new()).is_err());
        ctx.context_create_fence(fence(71, 6)).unwrap();
        assert_eq!(*done.lock().unwrap(), vec![70, 71]);
        drop(ctx);
    }

    /// The executor replies from inside wmtr_host_create, before the context has stored its
    /// handle (so that wake reads progress 0).
    unsafe extern "C" fn create_replying(
        ring: *mut c_void,
        ops: *const WmtrHostOps,
        ctx: *mut c_void,
    ) -> *mut c_void {
        *FAKE.lock().unwrap() = Some(Fake { ops, ctx, ring });
        reply(SLOT);
        ring
    }

    /// A reply that arrives while RING is still storing the executor handle is not lost: the
    /// fence waiting for it completes when RING returns, not at the next wake.
    #[test]
    fn reply_during_executor_start_is_not_lost() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (mut comp, handler) = component(done.clone());
        comp.lib.create = create_replying;
        let mut ctx = comp
            .create_context(8, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, SLOT, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(90, 6)).unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();
        assert_eq!(*done.lock().unwrap(), vec![90]);
        drop(ctx);
    }

    #[test]
    fn detach_reuses_va_without_growing_maps() {
        let (comp, handler) = component(Arc::new(Mutex::new(Vec::new())));
        let mut ctx = comp.new_context(handler);
        let size: u64 = 1 << 20;
        let r1 = ctx
            .context_create_blob(71, blob(1, size), None, None)
            .unwrap();
        let p1 = ctx.shared.blob(1).unwrap().0;
        assert_eq!(ctx.maps.len(), 1);
        ctx.detach(&r1);
        drop(r1);

        let r2 = ctx
            .context_create_blob(72, blob(2, size), None, None)
            .unwrap();
        let p2 = ctx.shared.blob(2).unwrap().0;
        assert_eq!(p2, p1, "detached VA of same size should be reused");
        assert_eq!(ctx.maps.len(), 1, "VA reuse must not grow self.maps");
        ctx.detach(&r2);
        drop(r2);

        for i in 0..24u64 {
            let r = ctx
                .context_create_blob(100 + i as u32, blob(10 + i, size), None, None)
                .unwrap();
            ctx.detach(&r);
        }
        assert_eq!(
            ctx.maps.len(),
            1,
            "repeated VA reuse must keep self.maps bounded"
        );
    }

    #[test]
    fn slot_62_63_broadcast_and_custom_ring_wake() {
        let _serial = serial();
        let done = Arc::new(Mutex::new(Vec::new()));
        let (comp, handler) = component(done.clone());
        let mut ctx = comp
            .create_context(9, RUTABAGA_CAPSET_WMTR, None, handler)
            .unwrap();
        ctx.context_create_blob(1, blob(0, 65536), None, None)
            .unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_RING, 0, 0), &[], Vec::new())
            .unwrap();

        // Slots 62 and 63 map to ring 63 (matching WMTR_CLIENT_SLOTS = 62).
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 62, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(100, 63)).unwrap();
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 63, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(101, 63)).unwrap();
        // Custom ring (>= 64) still wakes cleanly.
        ctx.submit_cmd(&mut cmd(WMTR_VGPU_WAIT, 10, 1), &[], Vec::new())
            .unwrap();
        ctx.context_create_fence(fence(102, 70)).unwrap();
        assert!(done.lock().unwrap().is_empty());

        reply(62);
        assert_eq!(*done.lock().unwrap(), vec![100]);
        reply(63);
        assert_eq!(*done.lock().unwrap(), vec![100, 101]);

        PROGRESS[10].fetch_add(1, Ordering::SeqCst);
        let (ops, ctx_ptr) = {
            let f = FAKE.lock().unwrap();
            let f = f.as_ref().unwrap();
            (f.ops, f.ctx)
        };
        unsafe { ((*ops).wake)(ctx_ptr, u32::MAX) };
        assert_eq!(*done.lock().unwrap(), vec![100, 101, 102]);
        drop(ctx);
    }
}
