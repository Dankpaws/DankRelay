#pragma once
#include <functional>
#include <mutex>
#include <string>
#include <thread>

namespace dr {

class WinClipboard {
public:
    using Callback = std::function<void(const std::string& b64_utf8)>;
    ~WinClipboard();
    bool start(Callback on_local_copy);
    bool set_from_mac_b64(const std::string& b64_utf8);
    void stop();

private:
    std::thread listener;
    void* window{};
    std::mutex text_mutex;
    std::string last_mac_text;
};

} // namespace dr
