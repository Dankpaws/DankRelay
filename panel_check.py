"""Opt-in, bounded comparison of the panel strip before SSH and after Metal."""
import json
import os
import queue
import threading
import time
import zlib


class PanelCheck:
    def __init__(self, directory):
        self.path = directory / "panel-check.json"
        self.jobs = queue.Queue(maxsize=96)
        self.until = time.monotonic()+180
        self.number = 0
        self.drag = False
        self.stopped = False
        self.closed = False
        self.worker = threading.Thread(target=self.run, daemon=True)
        self.worker.start()

    def submit(self, item):
        if self.stopped:
            return
        if time.monotonic() >= self.until:
            self.stopped = True
            return
        try:
            self.jobs.put_nowait(item)
        except queue.Full:
            # Never stall input or silently skip a decoder reference.
            self.stopped = True

    def frame(self, header, data):
        if self.stopped:
            return
        self.number += 1
        self.submit((self.number, header, bytes(data), self.drag))

    def report(self, line):
        try:
            n, edges, dark = map(int,line[1:].split())
            if 0 < n <= self.number and 0 <= edges <= 110080 and 0 <= dark <= 100:
                self.submit((n, edges, dark))
        except ValueError:
            return

    def close(self):
        self.closed = True
        self.worker.join(timeout=2)

    def run(self):
        stats = dict(compared=0,video=0,patch=0,drag=0,both_low=0,mac_only_low=0,
                     host_only_low=0,drag_both_low=0,drag_mac_only_low=0,unmatched=0,
                     losses=0,loss_on_base=0,loss_on_video=0,loss_on_patch=0,
                     recovered=0,longest_run=0)
        def save(state):
            tmp = self.path.with_suffix(f".{os.getpid()}.tmp")
            tmp.write_text(json.dumps(dict(stats,state=state)))
            tmp.replace(self.path)
        try:
            save("starting")
            import av
            import numpy as np
            pending = {}
            run = 0
            last = 0
            strip = np.zeros((32,3440),dtype=np.int16)
            while True:
                try:
                    job = self.jobs.get(timeout=.25)
                except queue.Empty:
                    if self.closed or self.stopped or time.monotonic()>=self.until:
                        save("overloaded" if self.stopped else "finished")
                        self.stopped = True
                        return
                    continue
                if len(job)==4:
                    n,header,data,drag = job
                    seq,kind,x,y,w,h,_ = header.split()
                    if kind==b"V":
                        if seq==b"0":
                            decoder=av.CodecContext.create("hevc","r")
                            decoder.thread_type="SLICE"
                        frame,=decoder.decode(av.Packet(data))
                        plane=frame.planes[0]
                        strip[:]=np.ndarray((1440,3440),dtype=np.uint8,buffer=plane,
                                            strides=(plane.line_size,1))[-32:]
                    else:
                        x,y,w,h=map(int,(x,y,w,h))
                        if y+h>1408:
                            if kind==b"Z":
                                data=zlib.decompress(data)
                            b,g,r,_=np.frombuffer(data,np.uint8).reshape(h,w,4)[max(0,1408-y):].astype(np.int32).transpose(2,0,1)
                            strip[max(0,y-1408):y+h-1408,x:x+w]=16+((47*r+157*g+16*b)>>8)
                    edges=int((np.abs(np.diff(strip,axis=1))>38).sum())
                    dark=int((strip<72).mean()*100)
                    pending[n]=(edges,dark,kind,drag,seq==b"0")
                    if len(pending)>180:
                        del pending[next(iter(pending))]
                        stats["unmatched"]+=1
                    continue
                n,me,md=job
                record=pending.pop(n,None)
                if record is None:
                    continue
                he,hd,kind,drag,base=record
                stats["compared"]+=1
                stats["video" if kind==b"V" else "patch"]+=1
                stats["drag"]+=int(drag)
                # Heuristic for the dark Breeze panel over the bright wallpaper.
                low,mac_low=he<300 and hd<60,me<300 and md<60
                if low and mac_low:
                    if not run:
                        stats["losses"]+=1
                        stats["loss_on_base" if base else "loss_on_video" if kind==b"V" else "loss_on_patch"]+=1
                    run+=1
                    stats["longest_run"]=max(stats["longest_run"],run)
                elif run:
                    stats["recovered"]+=1
                    run=0
                if low or mac_low:
                    key="both_low" if low and mac_low else ("mac_only_low" if mac_low else "host_only_low")
                    stats[key]+=1
                    if drag and key!="host_only_low":
                        stats["drag_"+key]+=1
                if time.monotonic()-last>.25 or low or mac_low or (drag and stats["drag"]==1):
                    save("running")
                    last=time.monotonic()
        except Exception:
            self.stopped=True
            save("decoder-error")
