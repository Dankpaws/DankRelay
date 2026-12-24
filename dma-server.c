// One trusted, single-plane surface on a private socketpair. Protocol v3.
#include "generated/server-header.h"
#include "display.h"
#define SHM_ONLY
#include "gpu.h"
#include <unistd.h>

static uint64_t modifier;
static uint32_t pitch;
static struct wl_resource *buffer;
static GLuint texture;
struct params { int fd,used; };
static void destroy(struct wl_client *c,struct wl_resource *r) {
    wl_resource_destroy(r);
}
static void cleanup(struct wl_resource *r) {
    struct params *p=wl_resource_get_user_data(r);
    if(p->fd>=0) close(p->fd);
    free(p);
}
static void add(struct wl_client *c,struct wl_resource *r,int fd,uint32_t plane,
                uint32_t offset,uint32_t stride,uint32_t hi,uint32_t lo) {
    struct params *p=wl_resource_get_user_data(r);
    if(p->used || p->fd>=0 || plane || offset || stride!=pitch ||
       (((uint64_t)hi<<32)|lo)!=modifier) {
        close(fd);
        wl_resource_post_error(r,ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT,
                               "unsupported DMA-BUF layout");
        return;
    }
    p->fd=fd;
}
static const struct wl_buffer_interface buf_ops={.destroy=destroy};
static void create_buffer(struct wl_client *c,struct wl_resource *r,uint32_t id,
                          int32_t width,int32_t height,uint32_t format,uint32_t flags) {
    struct params *p=wl_resource_get_user_data(r);
    if(p->used || p->fd<0 || texture || width!=W || height!=H ||
       format!=GBM_FORMAT_XRGB8888 || flags) {
        wl_resource_post_error(r,ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT,
                               "expected one opaque XRGB8888 surface");
        return;
    }
    p->used=1;
    texture=texture_from_fd(p->fd,pitch,modifier);
    p->fd=-1;
    buffer=wl_resource_create(c,&wl_buffer_interface,1,id);
    if(!buffer) { wl_client_post_no_memory(c); return; }
    wl_resource_set_implementation(buffer,&buf_ops,NULL,NULL);
    if(!id) zwp_linux_buffer_params_v1_send_created(r,buffer);
}
static void create_async(struct wl_client *c,struct wl_resource *r,
                         int32_t w,int32_t h,uint32_t fmt,uint32_t flags) {
    create_buffer(c,r,0,w,h,fmt,flags);
}
static const struct zwp_linux_buffer_params_v1_interface ops={
    .destroy=destroy,.add=add,.create=create_async,.create_immed=create_buffer};
static void create_params(struct wl_client *c,struct wl_resource *r,uint32_t id) {
    struct params *p=calloc(1,sizeof *p);
    struct wl_resource *res=wl_resource_create(c,&zwp_linux_buffer_params_v1_interface,
                                               wl_resource_get_version(r),id);
    if(!p || !res) { free(p); wl_client_post_no_memory(c); return; }
    p->fd=-1;
    wl_resource_set_implementation(res,&ops,p,cleanup);
}
static const struct zwp_linux_dmabuf_v1_interface dmabuf_ops={
    .destroy=destroy,.create_params=create_params};
static void bind_dma(struct wl_client *c,void *data,uint32_t v,uint32_t id) {
    struct wl_resource *r=wl_resource_create(c,&zwp_linux_dmabuf_v1_interface,v,id);
    if(!r) { wl_client_post_no_memory(c); return; }
    wl_resource_set_implementation(r,&dmabuf_ops,NULL,NULL);
    if(v>=3) zwp_linux_dmabuf_v1_send_modifier(r,GBM_FORMAT_XRGB8888,modifier>>32,modifier);
}
void dma_global(struct wl_display *d) {
    struct gbm_device *dev=graphics_init();
    struct gbm_bo *bo=gbm_bo_create(dev,W,H,GBM_FORMAT_XRGB8888,GBM_BO_USE_RENDERING);
    if(!bo || gbm_bo_get_plane_count(bo)!=1 || gbm_bo_get_offset(bo,0)) exit(1);
    modifier=gbm_bo_get_modifier(bo);
    pitch=gbm_bo_get_stride(bo);
    gbm_bo_destroy(bo);
    fprintf(stderr,"DMA-BUF XR24 modifier=%#lx stride=%u\n",(unsigned long)modifier,pitch);
    if(!wl_global_create(d,&zwp_linux_dmabuf_v1_interface,3,NULL,bind_dma)) exit(1);
}
GLuint dma_texture(struct wl_resource *r) {
    if(r!=buffer || !texture) exit(1);
    return texture;
}
