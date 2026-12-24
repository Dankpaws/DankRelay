#include "generated/client-header.h"
#include "display.h"
#define SHM_ONLY
#include "gpu.h"
#include <unistd.h>
#include <string.h>

static struct wl_compositor *comp;
static struct zwp_linux_dmabuf_v1 *dma;
static uint64_t layout;
static int supported;
static void format(void *data,struct zwp_linux_dmabuf_v1 *d,uint32_t f) {}
static void modifier(void *data,struct zwp_linux_dmabuf_v1 *d,uint32_t f,uint32_t hi,uint32_t lo) {
    if(f==GBM_FORMAT_XRGB8888 && (((uint64_t)hi<<32)|lo)==layout) supported=1;
}
static const struct zwp_linux_dmabuf_v1_listener formats={format,modifier};
static void bind_global(void *data,struct wl_registry *r,uint32_t id,const char *name,uint32_t v) {
    if(!strcmp(name,"wl_compositor"))
        comp=wl_registry_bind(r,id,&wl_compositor_interface,1);
    if(!strcmp(name,"zwp_linux_dmabuf_v1") && v>=3) {
        dma=wl_registry_bind(r,id,&zwp_linux_dmabuf_v1_interface,3);
        zwp_linux_dmabuf_v1_add_listener(dma,&formats,NULL);
    }
}
static void removed(void *d,struct wl_registry *r,uint32_t id) {}
static void release(void *data,struct wl_buffer *b) { *(int*)data=1; }
static void rect(int x,int y,int w,int h,int r,int g,int b) {
    glScissor(x,y,w,h);
    glClearColor(r/255.f,g/255.f,b/255.f,1);
    glClear(GL_COLOR_BUFFER_BIT);
}
int dma_scene(int fd,int paced) {
    struct gbm_device *dev=graphics_init();
    struct gbm_bo *bo=gbm_bo_create(dev,W,H,GBM_FORMAT_XRGB8888,GBM_BO_USE_RENDERING);
    if(!bo || gbm_bo_get_plane_count(bo)!=1 || gbm_bo_get_offset(bo,0)) return 1;
    layout=gbm_bo_get_modifier(bo);
    uint32_t stride=gbm_bo_get_stride(bo);
    texture_from_fd(gbm_bo_get_fd(bo),stride,layout);
    struct wl_display *d=wl_display_connect_to_fd(fd);
    if(!d) return 1;
    struct wl_registry *registry=wl_display_get_registry(d);
    struct wl_registry_listener listener={bind_global,removed};
    wl_registry_add_listener(registry,&listener,NULL);
    if(wl_display_roundtrip(d)<0 || wl_display_roundtrip(d)<0 || !comp || !supported) return 1;
    struct zwp_linux_buffer_params_v1 *p=zwp_linux_dmabuf_v1_create_params(dma);
    int plane=gbm_bo_get_fd(bo);
    if(plane<0) return 1;
    if(getenv("DR_TEST_BAD_STRIDE")) stride--;
    zwp_linux_buffer_params_v1_add(p,plane,0,0,stride,layout>>32,layout);
    close(plane);
    struct wl_buffer *buf=zwp_linux_buffer_params_v1_create_immed(p,W,H,GBM_FORMAT_XRGB8888,0);
    zwp_linux_buffer_params_v1_destroy(p);
    struct wl_surface *s=wl_compositor_create_surface(comp);
    int available=1;
    struct wl_buffer_listener releases={release};
    wl_buffer_add_listener(buf,&releases,&available);
    if(wl_display_roundtrip(d)<0) return 1;
    glEnable(GL_SCISSOR_TEST);
    for(int i=0;i<(paced?FRAMES+3:63);i++) {
        double target=pace(i,paced);
        if(i!=1) {
            if(i==2) {
                rect(W-16,H-32,16,3,255,255,255);
                rect(W-16,H-3,16,3,255,255,255);
                rect(W-10,H-32,4,32,255,255,255);
                wl_surface_damage(s,W-16,H-32,16,32);
            } else {
                rect(0,0,W,H,34,34,34);
                for(int x=128-(i*32)%256;x<W;x+=256) rect(x,0,128,H,221,221,221);
                rect(0,0,128,64,255,0,0);
                rect(0,H-64,128,64,0,0,255);
                wl_surface_damage(s,0,0,W,H);
            }
            // Complete writes before handing the buffer to the compositor.
            double start=now();
            glFinish();
            CHECK(glGetError());
            fprintf(stderr,"finish_ms %.4f\n",now()-start);
            available=0;
            wl_surface_attach(s,buf,0,0);
        }
        wl_surface_commit(s);
        if(wl_display_roundtrip(d)<0 || !available) return 1;
        if(target) fprintf(stderr,"slot_ms %.4f\n",now()-target);
    }
    wl_buffer_destroy(buf);
    zwp_linux_dmabuf_v1_destroy(dma);
    wl_display_disconnect(d);
    gbm_bo_destroy(bo);
    graphics_finish();
    return 0;
}
