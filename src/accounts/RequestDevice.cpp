#include "accounts/RequestDevice.h"
#include "common/Crypto.h"
#include "common/Http.h"
#include "common/Settings.h"
#include <windows.h>
#include <algorithm>
#include <chrono>
#include <stdexcept>

namespace requestDevice {
bool validId(const std::string& id) {
    return !id.empty() && id.size() <= 20 && id.find_first_not_of("0123456789") == std::string::npos &&
           id.find_first_not_of('0') != std::string::npos;
}
namespace {
std::string field(const Json& j, const char* name) {
    return j.get(name, Json("")).asString();
}
std::string osVersion() {
    OSVERSIONINFOW v{};
    v.dwOSVersionInfoSize = sizeof(v);
    using GetVersion = LONG (WINAPI*)(OSVERSIONINFOW*);
    auto fn = reinterpret_cast<GetVersion>(GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetVersion"));
    if (!fn || fn(&v) != 0) throw std::runtime_error("读取 Windows 版本失败");
    return std::to_string(v.dwMajorVersion) + "." + std::to_string(v.dwMinorVersion) + "." + std::to_string(v.dwBuildNumber);
}
Json request(const char* method, const std::string& url, const Json& body) {
    http::Headers headers;
    headers.set("Content-Type", "application/json");
    headers.set("User-Agent", "TraeClient/TTNet");
    auto response = http::send(method, url, headers, body.isNull() ? "" : body.dump(), 30000, 15000);
    if (!response.ok()) throw std::runtime_error("设备注册服务请求失败，HTTP " + std::to_string(response.status));
    Json result;
    if (!Json::parse(response.body, result) || !result.isObject())
        throw std::runtime_error("设备注册服务响应格式错误");
    return result;
}
}

bool ensure(Account& account, bool localCredentials) {
    auto profile = account.auth.raw.get("requestDevice", Json::object());
    const auto savedId = field(profile, "deviceId");
    if (validId(savedId) && validId(field(profile, "installId")) &&
        profile.get("activated", Json(false)).asBool()) {
        bool changed = account.deviceId != savedId;
        account.deviceId = savedId;
        return changed;
    }
    if (account.auth.userId.empty()) throw std::runtime_error("设备注册缺少账号标识");

    // 已保存的账号注册资料优先；本地 AHA ID 在重新读取和重启后继续复用。
    if (localCredentials && profile.empty()) {
        if (validId(account.deviceId)) return false;
        for (const auto& edition : Storage::discoverEditions()) {
            if (edition.id != account.editionId) continue;
            auto deviceId = Storage::readAhaDeviceId(edition.userDir);
            if (validId(deviceId)) {
                account.deviceId = std::move(deviceId);
                return true;
            }
        }
    }

    // 逻辑设备按账号固定，同一账号重新登录、注册重试仍使用同一份资料。
    // 此处独立于 OAuth DeviceInfo 和设备私钥，也无需读取 Trae 的本机缓存。
    if (field(profile, "pcUuid").empty()) {
        auto seed = crypto::sha512Hex("TraeRelay/request-device/v1|" + account.editionId + "|" + account.auth.userId);
        auto uuid = seed.substr(0, 8) + "-" + seed.substr(8, 4) + "-4" + seed.substr(13, 3) +
                    "-8" + seed.substr(17, 3) + "-" + seed.substr(20, 12);
        profile.set("pcUuid", uuid);
        std::string mac = "02";
        for (size_t i = 32; i < 42; i += 2) mac += ":" + seed.substr(i, 2);
        profile.set("mac", mac);
    }
    auto version = settings::get()->ideVersion;
    if (version.empty()) version = "3.4.32";
    if (version.find_first_not_of("0123456789.") != std::string::npos)
        throw std::runtime_error("设备注册需要数字点分格式的 IDE 版本");
    const auto os = osVersion();
    const std::string query = "?aid=787976&channel=stable&os=Windows&os_version=" + os +
        "&device_platform=PC&version_code=" + version + "&pc_uuid=" + field(profile, "pcUuid") + "&pc_serial=";
    if (!validId(savedId) || !validId(field(profile, "installId"))) {
        Json h = Json::object();
        h.set("device_id", 0); h.set("install_id", 0); h.set("aid", 787976);
        h.set("os", "Windows"); h.set("device_platform", "PC"); h.set("mc", field(profile, "mac"));
        h.set("channel", "stable"); h.set("package", "com.trae.app"); h.set("language", "zh-CN");
        h.set("app_version", version); h.set("os_version", os); h.set("device_model", "PC");
        h.set("time_zone", 8); h.set("tz_name", "Asia/Shanghai"); h.set("tz_offset", 28800);
        h.set("app_region", "CN"); h.set("app_language", "zh-CN"); h.set("display_name", "Trae CN");
        h.set("pc_uuid", field(profile, "pcUuid")); h.set("pc_serial", "");
        Json body = Json::object();
        body.set("header", h); body.set("magic_tag", "ss_app_log");
        body.set("_gen_time", Json((int64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::system_clock::now().time_since_epoch()).count()));
        auto registered = request("POST", "https://log.snssdk.com/service/2/desktop/device_register/" + query, body);
        auto deviceId = field(registered, "device_id_str"), installId = field(registered, "install_id_str");
        if (!validId(deviceId) || !validId(installId)) throw std::runtime_error("设备注册未返回有效的设备 ID");
        profile.set("deviceId", deviceId); profile.set("installId", installId);
        profile.set("activated", false);
    }
    auto activated = request("GET", "https://log.snssdk.com/service/2/app_alert_check/" + query +
        "&app_name=Trae%20CN&device_id=" + field(profile, "deviceId") + "&iid=" + field(profile, "installId"), Json());
    if (field(activated, "message") != "success" && !activated.get("is_activated", Json(false)).asBool())
        throw std::runtime_error("设备激活失败，请稍后重试");
    profile.set("activated", true);
    account.auth.raw.set("requestDevice", profile);
    account.deviceId = field(profile, "deviceId");
    return true;
}
}
