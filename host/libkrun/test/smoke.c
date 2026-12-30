// Configure the devices the launcher links against, without creating or starting a VM.
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <libkrun.h>
#include <libkrun_steamac_gpu.h>
#include <vraudio.h> // host/vrhost/include: the region krun_snd_control_set_vr_audio maps

static bool write_error(void *data, KrunStr message)
{
    (void)data;
    return fwrite(message.data, 1, message.len, stderr) == message.len;
}

static void check(const char *what, bool success, KrunError error)
{
    if (success && !error)
        return;

    fprintf(stderr, "%s failed", what);
    if (error) {
        KrunPushStrVtable vtable = KRUN_VTABLE(KrunPushStrVtable, .push = write_error);
        KrunVtableHandle writer = KRUN_TEMP_OBJ(KRUN_PUSH_STR_TYPE_TAG, &vtable, NULL);
        fputs(": ", stderr);
        krun_error_message(error, &writer);
        krun_error_destroy(error);
    }
    fputc('\n', stderr);
    exit(EXIT_FAILURE);
}

int main(void)
{
    KrunError error = NULL;
    KrunVmmBuilder builder = krun_vmm_builder_new();
    KrunMmioDeviceManager devices = krun_mmio_device_manager_new();
    check("krun_vmm_builder_new", builder != NULL, NULL);
    check("krun_mmio_device_manager_new", devices != NULL, NULL);

    KrunResult result = krun_vmm_builder_vcpus(builder, 4, &error);
    check("krun_vmm_builder_vcpus", result == KRUN_RESULT_SUCCESS, error);
    result = krun_vmm_builder_ram_mib(builder, 4096, &error);
    check("krun_vmm_builder_ram_mib", result == KRUN_RESULT_SUCCESS, error);
    krun_vmm_builder_shutdown_support(builder, true);

    KrunGpuDevice gpu = krun_gpu_device_new(KRUN_GPU_CAPSET_VENUS, &error);
    check("krun_gpu_device_new", gpu != NULL, error);
    krun_gpu_device_set_shm_size(gpu, 1ULL << 33);

    // The GPU and input workers never start, so these backends have no callbacks.
    KrunDisplayBackendVtable display_vtable = KRUN_VTABLE(KrunDisplayBackendVtable);
    KrunDisplayBackend display = krun_vtable_handle_new(KRUN_DISPLAY_BACKEND_TYPE_TAG, &display_vtable, NULL);
    check("display backend handle", display != NULL, NULL);
    krun_gpu_device_set_display_backend(gpu, display);
    krun_mmio_device_manager_add(devices, gpu);

    KrunInputBackendVtable input_vtable = KRUN_VTABLE(KrunInputBackendVtable);
    KrunInputBackend input = krun_vtable_handle_new(KRUN_INPUT_BACKEND_TYPE_TAG, &input_vtable, NULL);
    check("input backend handle", input != NULL, NULL);
    KrunInputDevice input_device = krun_input_device_new(input);
    check("krun_input_device_new", input_device != NULL, NULL);
    krun_mmio_device_manager_add(devices, input_device);

    check("krun_display_resize before VM start",
          krun_display_resize(0, 1600, 1000, 423, 265) == -ENODEV, NULL);
    check("krun_gpu_get_activity before VM start", krun_gpu_get_activity(NULL, NULL) == -ENODEV, NULL);

    KrunBalloonDevice balloon = krun_balloon_device_new(&error);
    check("krun_balloon_device_new", balloon != NULL, error);
    krun_balloon_device_set_free_page_reporting_mode(balloon, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE);
    krun_mmio_device_manager_add(devices, balloon);

    KrunConsoleBuilder con = krun_console_device_builder();
    check("krun_console_device_builder", con != NULL, NULL);
    result = krun_console_builder_add_inout_port(con, KRUN_STR("fx.progress"), -1, 2, NULL, &error);
    check("krun_console_builder_add_inout_port", result == KRUN_RESULT_SUCCESS, error);
    KrunConsoleDevice console = krun_console_builder_build(con, &error);
    check("krun_console_builder_build", console != NULL, error);
    krun_mmio_device_manager_add(devices, console);

    // VR audio region (patch 0035): created as the launcher does, shm object + vra_region_init.
    KrunSndDevice sound = krun_snd_device_new();
    check("krun_snd_device_new", sound != NULL, NULL);
    KrunSndControl control = krun_snd_device_control(sound);
    check("krun_snd_device_control", control != NULL, NULL);
    char name[64];
    snprintf(name, sizeof name, "/krun-smoke-%d", (int)getpid());
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    shm_unlink(name);
    check("shm_open + ftruncate(VRA_REGION_BYTES)", fd >= 0 && ftruncate(fd, VRA_REGION_BYTES) == 0, NULL);
    check("set_vr_audio(zeroed region)", krun_snd_control_set_vr_audio(control, fd, 0) == -EINVAL, NULL);
    struct vra_region *region = mmap(NULL, VRA_REGION_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check("mmap(region)", region != MAP_FAILED, NULL);
    vra_region_init(region);
    check("set_vr_audio(region, 0)", krun_snd_control_set_vr_audio(control, fd, 0) == 0, NULL);
    check("set_vr_audio(region, MUTE_LOCAL)",
          krun_snd_control_set_vr_audio(control, fd, KRUN_SND_VR_MUTE_LOCAL) == 0, NULL);
    check("set_vr_audio(unknown flag)", krun_snd_control_set_vr_audio(control, fd, 2) == -EINVAL, NULL);
    check("set_vr_audio(not an fd)", krun_snd_control_set_vr_audio(control, 9999, 0) == -EINVAL, NULL);
    check("set_vr_audio(-1) [detach]", krun_snd_control_set_vr_audio(control, -1, 0) == 0, NULL);
    munmap(region, VRA_REGION_BYTES);
    close(fd);
    krun_mmio_device_manager_add(devices, sound);
    krun_snd_control_destroy(control);

    krun_vmm_builder_devices(builder, devices);
    krun_vmm_builder_destroy(builder);

    puts("OK");
    return 0;
}
