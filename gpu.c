#include <wayland-client.h>
#include <unistd.h>
#include <string.h>
#include "gpu.h"

static struct wl_compositor *comp;
static struct wl_proxy *factory;
static void bind_global(void *data,struct wl_registry *r,uint32_t id,
                        const char *name,uint32_t version) {
    if(!strcmp(name,"wl_compositor"))
        comp=wl_registry_bind(r,id,&wl_compositor_interface,1);
    if(!strcmp(name,gpu_interface.name))
        factory=wl_registry_bind(r,id,&gpu_interface,1);
}
static void removed(void *d,struct wl_registry *r,uint32_t id) {}
static void released(void *data,struct wl_buffer *b) { *(int*)data=1; }

int gpu_scene(int fd,int lifetime,int paced) {
    struct wl_display *d=wl_display_connect_to_fd(fd);
    if(!d) return 1;
    struct wl_registry *registry=wl_display_get_registry(d);
    struct wl_registry_listener listener={bind_global,removed};
    wl_registry_add_listener(registry,&listener,NULL);
    if(wl_display_roundtrip(d)<0 || !comp || !factory) return 1;
    CUdevice dev;
    CUcontext ctx;
    CUmodule module;
    CUfunction draw;
    CUdeviceptr ptr;
    CUevent ready;
    CUipcMemHandle mem;
    CUipcEventHandle event;
    CHECK(cuInit(0));
    CHECK(cuDeviceGet(&dev,0));
    CHECK(cuDevicePrimaryCtxRetain(&ctx,dev));
    CHECK(cuCtxSetCurrent(ctx));
    CHECK(cuModuleLoad(&module,"draw.ptx"));
    CHECK(cuModuleGetFunction(&draw,module,"draw"));
    CHECK(cuMemAlloc(&ptr,STRIDE*H));
    CHECK(cuEventCreate(&ready,CU_EVENT_INTERPROCESS|CU_EVENT_DISABLE_TIMING));
    CHECK(cuIpcGetMemHandle(&mem,ptr));
    CHECK(cuIpcGetEventHandle(&event,ready));
    struct wl_array a={sizeof mem,sizeof mem,&mem},b={sizeof event,sizeof event,&event};
    struct wl_buffer *buf=(void*)wl_proxy_marshal_flags(factory,0,&wl_buffer_interface,1,0,NULL,&a,&b);
    struct wl_surface *s=wl_compositor_create_surface(comp);
    int free_buffer=1, stride=STRIDE/4;
    struct wl_buffer_listener release={released};
    wl_buffer_add_listener(buf,&release,&free_buffer);
    // Import and initialize the encoder before starting the timed segment.
    if(wl_display_roundtrip(d)<0) return 1;
    for(int i=0;i<(paced?FRAMES+3:63);i++) {
        if(!free_buffer) return 1;
        double target=pace(i,paced);
        if(i!=1) {
            void *args[]={&ptr,&stride,&i};
            CHECK(cuLaunchKernel(draw,(W+31)/32,H/8,1,32,8,1,0,NULL,args,NULL));
            CHECK(cuEventRecord(ready,NULL));
            free_buffer=0;
            wl_surface_attach(s,buf,0,0);
            if(i==2) wl_surface_damage(s,W-16,H-32,16,32);
            else wl_surface_damage(s,0,0,W,H);
        }
        wl_surface_commit(s);
        if(wl_display_roundtrip(d)<0 || !free_buffer) return 1;
        if(target) fprintf(stderr,"slot_ms %.4f\n",now()-target);
    }
    wl_display_disconnect(d);
    // Keep the exporter alive until the compositor closes the imported mapping.
    char ack;
    if(read(lifetime,&ack,1)!=1) return 1;
    CHECK(cuEventDestroy(ready));
    CHECK(cuMemFree(ptr));
    CHECK(cuModuleUnload(module));
    CHECK(cuDevicePrimaryCtxRelease(dev));
    return 0;
}
