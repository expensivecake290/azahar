// Copyright 2026 Citra Emulator Project / Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#pragma once

#include <functional>
#include <memory>
#include <vector>
#include "input_common/main.h"

namespace Common {
class ParamPackage;
}

namespace InputCommon::GameController {

class State {
public:
    using Pollers = std::vector<std::unique_ptr<Polling::DevicePoller>>;

    /// Unregisters GameController device factories and shuts them down.
    virtual ~State() = default;

    virtual Pollers GetPollers(Polling::DeviceType type) = 0;
};

/// Creates the Apple GameController backend.
std::unique_ptr<State> Init(std::function<void()> profile_changed_callback);

/// Builds default 3DS button and analog bindings for an Apple controller input.
Common::ParamPackage GetButtonBind(const Common::ParamPackage& params, int button);
Common::ParamPackage GetAnalogBind(const Common::ParamPackage& params, int analog);

} // namespace InputCommon::GameController
