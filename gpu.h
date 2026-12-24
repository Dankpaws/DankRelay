#pragma once
#include <cuda.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

enum { W=3440, H=1440, STRIDE=13824, FRAMES=600 };
#ifdef APP_TEST
extern int out_w, out_h;
#define CUR_W out_w
#define CUR_H out_h
#else
#define CUR_W W
#define CUR_H H
#endif
#define CHECK(call) do { int rc=(call); if(rc){fprintf(stderr,"%s: %d\n",#call,rc);exit(1);} }while(0)
static inline double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC,&ts);
    return ts.tv_sec*1000.0+ts.tv_nsec/1e6;
}

static inline double pace(int i,int paced) {
    static double epoch;
    if(!paced || i<3) return 0;
    if(i==3) epoch=now()+5;
    double target=epoch+(i-3)*1000.0/60;
    long long ns=target*1e6;
    struct timespec ts={ns/1000000000,ns%1000000000};
    CHECK(clock_nanosleep(CLOCK_MONOTONIC,TIMER_ABSTIME,&ts,NULL));
    return target;
}

#ifndef SHM_ONLY
// Private v1 test protocol: create_buffer(new_id wl_buffer, memory, ready).
// Fixed dimensions, device 0 and XRGB8888. Never accept arbitrary peers.
static const struct wl_interface *types[]={&wl_buffer_interface,NULL,NULL};
static const struct wl_message methods[]={{"create_buffer","naa",types}};
static const struct wl_interface gpu_interface={"dr_cuda",1,1,methods,0,NULL};
#endif
