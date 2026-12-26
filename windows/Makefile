CXX = g++
CXXFLAGS = -std=c++20 -O2 -Wall -Wextra -DUNICODE -D_UNICODE -DWIN32_LEAN_AND_MEAN -DNOMINMAX
CPPFLAGS += -D_WIN32_WINNT=0x0A00
LDFLAGS += -static
STATIC_LIBS =
MEDIA_LIBS = -ld3d11 -ldxgi -lmfplat -lmf -lmfuuid -lole32 -loleaut32 -luuid
SYSTEM_LIBS = -lws2_32 -lwtsapi32 -ladvapi32 -luser32 -lgdi32 -lz
VIDEO = capture.o encoder.o
HOST = host_main.o $(VIDEO) input.o display_mgr.o clipboard.o
PROBE = win_probe.o $(VIDEO)
PROGRAMS = win_probe.exe dankrelay-win-host.exe dankrelay-win-svc.exe

.PHONY: all clean
all: $(PROGRAMS)

win_probe.exe: $(PROBE)
	$(CXX) $(LDFLAGS) -o $@ $^ $(MEDIA_LIBS) $(SYSTEM_LIBS) $(STATIC_LIBS) $(LDLIBS)

dankrelay-win-host.exe: $(HOST)
	$(CXX) $(LDFLAGS) -o $@ $^ $(MEDIA_LIBS) $(SYSTEM_LIBS) $(STATIC_LIBS) $(LDLIBS)

dankrelay-win-svc.exe: service.o
	$(CXX) $(LDFLAGS) -o $@ $^ -lwtsapi32 -ladvapi32 -luser32 $(STATIC_LIBS) $(LDLIBS)

%.o: %.cpp
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -MMD -MP -c $< -o $@

OBJECTS = $(sort $(HOST) $(PROBE) service.o)
clean:
	$(RM) $(PROGRAMS) $(OBJECTS) $(OBJECTS:.o=.d)

-include $(OBJECTS:.o=.d)
