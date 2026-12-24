// One trusted wl_shm producer. Roundtrips fence reuse of the test buffer.
#define _GNU_SOURCE
#include <wayland-client.h>
#include <sys/mman.h>
#include <unistd.h>
#include <assert.h>
#include <string.h>
#define SHM_ONLY
#include "gpu.h"
static struct wl_compositor *comp;
static struct wl_shm *shm;
static void bind_global(void *data, struct wl_registry *r, uint32_t id,
                        const char *name, uint32_t version) {
    if (!strcmp(name,"wl_compositor"))
        comp = wl_registry_bind(r,id,&wl_compositor_interface,1);
    if (!strcmp(name,"wl_shm"))
        shm = wl_registry_bind(r,id,&wl_shm_interface,1);
}
static void removed(void *d, struct wl_registry *r, uint32_t id) {}

int scene(int socket_fd,int paced) {
    enum { N=W*H*4 };
    struct wl_display *d=wl_display_connect_to_fd(socket_fd);
    assert(d);
    struct wl_registry *r=wl_display_get_registry(d);
    struct wl_registry_listener listener={bind_global,removed};
    wl_registry_add_listener(r,&listener,NULL);
    if (wl_display_roundtrip(d)<0 || !comp || !shm) return 1;
    int fd=memfd_create("scene",MFD_CLOEXEC);
    if (fd<0 || ftruncate(fd,N)) return 1;
    uint32_t *p=mmap(NULL,N,PROT_WRITE|PROT_READ,MAP_SHARED,fd,0);
    if (p==MAP_FAILED) return 1;
    struct wl_shm_pool *pool=wl_shm_create_pool(shm,fd,N);
    struct wl_buffer *b=wl_shm_pool_create_buffer(pool,0,W,H,W*4,WL_SHM_FORMAT_XRGB8888);
    struct wl_surface *s=wl_compositor_create_surface(comp);
    for (int i=0;i<(paced?FRAMES+3:63);i++) {
        double target=pace(i,paced);
        if (i==2) {
            // White I glyph in the last 16x32 pixels.
            for (int y=0;y<32;y++) for (int x=0;x<16;x++)
                if (y<3 || y>=29 || (x>=6 && x<10))
                    p[(H-32+y)*W+W-16+x]=0xffffffff;
            wl_surface_damage(s,W-16,H-32,16,32);
        } else if (i!=1) {
            for (int y=0;y<H;y++) for (int x=0;x<W;x++)
                p[y*W+x]=0xff000000 | (((x+32*i)/128)%2 ? 0xdddddd : 0x222222);
            wl_surface_damage(s,0,0,W,H);
        }
        if (i!=1) wl_surface_attach(s,b,0,0);
        wl_surface_commit(s);
        if (wl_display_roundtrip(d)<0) return 1;
        if(target) fprintf(stderr,"slot_ms %.4f\n",now()-target);
    }
    wl_display_disconnect(d);
    return 0;
}
