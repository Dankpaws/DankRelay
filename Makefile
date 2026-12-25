SHELL := /bin/bash
CUDA ?= /usr/local/cuda
CPPFLAGS += -I$(CUDA)/include
CFLAGS += -Wall -O2
PREFIX ?= /usr
SCANNER ?= $(PREFIX)/bin/wayland-scanner
XML = $(PREFIX)/share/wayland-protocols/stable/linux-dmabuf/linux-dmabuf-v1.xml
probe: probe.c scene.c gpu.c gpu.h display.c display.h dma-client.c dma-server.c generated/protocol.c generated/server-header.h generated/client-header.h
	$(CC) $(CPPFLAGS) -I$(PREFIX)/include $(CFLAGS) $(filter %.c,$^) -o $@ -l:libwayland-server.so.0 -l:libwayland-client.so.0 -lcuda -lnvidia-encode -l:libEGL.so.1 -l:libGL.so.1 -l:libgbm.so.1
generated:
	mkdir -p $@
generated/%.h: $(XML) | generated
	$(SCANNER) $* $< $@
generated/protocol.c: $(XML) | generated
	$(SCANNER) private-code $< $@
draw.ptx: draw.cu
	$(CUDA)/bin/nvcc -ccbin gcc-15 -ptx -arch=compute_120 $< -o $@
check: probe draw.ptx
	set -o pipefail; timeout 20 ./probe | python3 verify.py
	set -o pipefail; timeout 20 ./probe --gpu | python3 verify.py
	set -o pipefail; timeout 20 ./probe --dma | python3 verify.py --dma
	python3 reject.py
bench-dma: probe
	python3 bench.py --dma
bench: probe draw.ptx
	python3 bench.py
.PHONY: check bench bench-dma

terminal: probe.c display.c terminal.c input.c display.h gpu.h
	$(CC) $(CPPFLAGS) -I$(PREFIX)/include -I$(PREFIX)/include/wlroots-0.20 -I$(PREFIX)/include/pixman-1 -I$(PREFIX)/include/libdrm $(CFLAGS) -DAPP_TEST -DWLR_USE_UNSTABLE -Wno-unused-function $(filter %.c,$^) -L$(PREFIX)/lib64 -Wl,-rpath-link,$(PREFIX)/lib64 -o $@ -lwlroots-0.20 -l:libwayland-server.so.0 -l:libpixman-1.so.0 -lcuda -lnvidia-encode -l:libEGL.so.1 -l:libGL.so.1 -l:libgbm.so.1 -l:libxkbcommon.so.0 -lm -lz
.PHONY: check-terminal
check-sparse:
	@set -e; bin=$$(mktemp ./sparse-test.XXXXXX); trap 'rm -f "$$bin"' EXIT; \
	$(CC) $(CPPFLAGS) -I$(PREFIX)/include $(CFLAGS) sparse_test.c -o "$$bin" -l:libEGL.so.1 -l:libGL.so.1 -l:libgbm.so.1; \
	"$$bin"
.PHONY: check-sparse
check-terminal: terminal
	PREFIX=$(PREFIX) python3 terminal_test.py
check-encoder:
	@set -e; bin=$$(mktemp ./encoder-test.XXXXXX); trap 'rm -f "$$bin"' EXIT; \
	$(CC) $(CPPFLAGS) -I$(PREFIX)/include $(CFLAGS) -Wno-unused-function -DAPP_TEST encoder_test.c -o "$$bin" -l:libwayland-server.so.0 -lcuda -lz; \
	"$$bin"
.PHONY: check-encoder
