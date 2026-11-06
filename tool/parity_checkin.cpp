// parity_checkin.cpp - 上游真实 doCheckin 的判定逻辑基准。
// 直接复用 AccountPool.cpp 里的 findCheckinFlagDeep / findCodeDeep 语义，
// 输出 (code, flag) 供 Dart 端比对状态机。
#include "common/Json.h"
#include <iostream>
#include <string>

// 从 AccountPool.cpp 复制的两个静态函数（语义必须完全一致）。
static bool parseBool(const Json* j, bool& out) {
    if (!j) return false;
    if (j->isBool()) { out = j->asBool(); return true; }
    if (j->isInt()) { out = j->asInt() != 0; return true; }
    if (j->isString()) {
        auto s = j->asString();
        for (auto& c : s) c = (char)tolower(c);
        if (s == "true" || s == "1") { out = true; return true; }
        if (s == "false" || s == "0") { out = false; return true; }
    }
    return false;
}

static bool findCheckinFlagDeep(const Json& j, bool& value, int depth = 0) {
    if (depth > 8) return false;
    auto parse = [](const Json* p, bool& out) { return parseBool(p, out); };
    if (j.isObject()) {
        bool found = false;
        for (auto key : {"checked_in", "did_checked_in", "didCheckedIn"}) {
            bool parsed = false;
            if (parse(j.find(key), parsed)) {
                found = true;
                if (parsed) { value = true; return true; }
            }
        }
        if (found) { value = false; return true; }
        for (auto key : {"already_checked_in", "is_checked_in", "has_checked_in",
                         "isCheckIn", "checkedIn", "claimed", "alreadyClaimed",
                         "checkin_status", "checkinStatus"}) {
            bool parsed = false;
            if (parse(j.find(key), parsed)) { value = parsed; return true; }
        }
        for (auto& m : j.members()) {
            bool child = false;
            if (findCheckinFlagDeep(m.second, child, depth + 1)) { value = child; return true; }
        }
        return false;
    }
    if (j.isArray()) {
        for (size_t i = 0; i < j.size(); ++i) {
            bool child = false;
            if (findCheckinFlagDeep(j.at(i), child, depth + 1)) { value = child; return true; }
        }
    }
    return false;
}

static bool findCodeDeep(const Json& j, int& code, int depth = 0) {
    if (depth > 8) return false;
    if (j.isObject()) {
        for (auto key : {"code", "status_code", "error_code"}) {
            const Json* v = j.find(key);
            if (!v) continue;
            int candidate = 0;
            if (v->isInt()) candidate = (int)v->asInt();
            if (v->isString()) { try { candidate = std::stoi(v->asString()); } catch (...) {} }
            if (candidate != 0) { code = candidate; return true; }
        }
        for (auto& m : j.members()) {
            if (findCodeDeep(m.second, code, depth + 1)) return true;
        }
    }
    if (j.isArray()) {
        for (size_t i = 0; i < j.size(); ++i)
            if (findCodeDeep(j.at(i), code, depth + 1)) return true;
    }
    return false;
}

// 与上游 doCheckin 的 state() 完全一致。
static int state(const Json& response) {
    int code = 0;
    if (findCodeDeep(response, code) && code != 0) return code == 9095 ? -2 : -1;
    bool checked = false;
    if (!findCheckinFlagDeep(response, checked)) return -1;
    if (!checked) return 2;
    const Json* accountFlag = response.find("checked_in");
    if (accountFlag && accountFlag->isBool() && !accountFlag->asBool()) return -2;
    return 1;
}

int main() {
    const char* samples[] = {
        R"({"code":0,"did_checked_in":true})",
        R"({"code":0,"did_checked_in":false})",
        R"({"code":0})",
        R"({"code":9095})",
        R"({"code":9074})",
        R"({"data":{"code":9095}})",
        R"({"checked_in":true})",
        R"({"checked_in":false,"did_checked_in":true})",
        R"({"checked_in":true,"did_checked_in":false})",
        R"({"checked_in":false,"did_checked_in":false})",
        R"({"data":{"checked_in":true}})",
        R"({"already_checked_in":true})",
        R"({"is_checked_in":"1"})",
        R"({"checkin_status":false})",
        R"({"didCheckedIn":"true"})",
        R"({"checked_in":"1"})",
        R"({"data":{"alreadyClaimed":true}})",
        R"({"claimed":false})",
    };
    for (auto s : samples) {
        Json j;
        if (!Json::parse(s, j)) { std::cout << s << "\tPARSE_FAIL\n"; continue; }
        std::cout << s << "\t" << state(j) << "\n";
    }
    return 0;
}
