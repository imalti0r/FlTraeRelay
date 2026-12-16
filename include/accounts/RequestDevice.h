#pragma once
#include "accounts/AccountPool.h"

namespace requestDevice {
bool validId(const std::string& id);
// 复用已保存的注册资料；本地凭据可读取 Trae 的设备 ID，缺失时按账号注册。
// 返回是否更新了需保存的账号资料，失败抛出异常并停止账号启用。
bool ensure(Account& account, bool localCredentials = false);
}
