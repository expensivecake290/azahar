// Copyright 2026 Citra Emulator Project / Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <tuple>
#include <unordered_map>
#include <utility>
#include <vector>

#include <fmt/format.h>

#include "common/logging/log.h"
#include "common/param_package.h"
#include "common/settings.h"
#include "core/frontend/input.h"
#include "input_common/gamecontroller/gamecontroller.h"

namespace InputCommon::GameController {
namespace {

constexpr const char* EngineName = "gamecontroller";
constexpr float PressedThreshold = 0.5f;
constexpr float AxisTriggerThreshold = 0.5f;
// GameController already applies deadzone and saturation before delivering values.
constexpr float DefaultDeadzone = 0.0f;

// Inputs exposed by Apple's GCExtendedGamepad profile.
enum class Button : int {
    A = 0,
    B,
    X,
    Y,
    DpadUp,
    DpadDown,
    DpadLeft,
    DpadRight,
    L,
    R,
    ZL,
    ZR,
    Start,
    Select,
    Home,
    LeftStick,
    RightStick,
    NumButtons,
};

enum class Axis : int {
    LeftX = 0,
    LeftY,
    RightX,
    RightY,
    NumAxes,
};

constexpr size_t ButtonCount = static_cast<size_t>(Button::NumButtons);
constexpr size_t AxisCount = static_cast<size_t>(Axis::NumAxes);

constexpr std::array<const char*, ButtonCount> ButtonNames = {
    "A",          "B",          "X",          "Y",          "D-Pad Up", "D-Pad Down",
    "D-Pad Left", "D-Pad Right", "LB",        "RB",         "Left Trigger", "Right Trigger",
    "Start",      "Select/Back", "Home",      "LS Click",   "RS Click",
};

constexpr std::array<const char*, AxisCount> AxisNames = {
    "Left Stick X",
    "Left Stick Y",
    "Right Stick X",
    "Right Stick Y",
};

// 3DS physical layout: A is right, B is bottom, X is top, Y is left.
// Apple's standard face buttons are Y top, X left, B right, A bottom.
constexpr std::array<Button, Settings::NativeButton::NumButtons> NativeToButton = {{
    Button::B,        // A
    Button::A,        // B
    Button::Y,        // X
    Button::X,        // Y
    Button::DpadUp,   // Up
    Button::DpadDown, // Down
    Button::DpadLeft, // Left
    Button::DpadRight,// Right
    Button::L,        // L
    Button::R,        // R
    Button::Start,    // Start
    Button::Select,   // Select
    Button::NumButtons, // Debug has no default mapping
    Button::NumButtons, // GPIO14 has no default mapping
    Button::ZL,       // ZL
    Button::ZR,       // ZR
    Button::Home,     // Home
    Button::NumButtons, // Power has no default mapping
}};

std::string MakeGUID(GCController* controller) {
    std::string identity;
    if (controller.vendorName) {
        identity += controller.vendorName.UTF8String;
    }
    identity += '|';
    if (controller.productCategory) {
        identity += controller.productCategory.UTF8String;
    }

    // FNV-1a gives a stable identifier for the controller model.
    u64 hash = 14695981039346656037ull;
    for (const unsigned char c : identity) {
        hash ^= c;
        hash *= 1099511628211ull;
    }
    return fmt::format("gc-{:016x}", hash);
}

Common::ParamPackage MakeButtonParam(const std::string& guid, int port, Button button) {
    Common::ParamPackage params{{"engine", EngineName}, {"api", "controller"}};
    params.Set("guid", guid);
    params.Set("port", port);
    params.Set("button", static_cast<int>(button));
    params.Set("name", ButtonNames[static_cast<size_t>(button)]);
    return params;
}

Common::ParamPackage MakeAnalogParam(const std::string& guid, int port, Axis axis_x,
                                     Axis axis_y) {
    Common::ParamPackage params{{"engine", EngineName}, {"api", "controller"}};
    params.Set("guid", guid);
    params.Set("port", port);
    params.Set("axis_x", static_cast<int>(axis_x));
    params.Set("name_x", AxisNames[static_cast<size_t>(axis_x)]);
    params.Set("axis_y", static_cast<int>(axis_y));
    params.Set("name_y", AxisNames[static_cast<size_t>(axis_y)]);
    params.Set("deadzone", DefaultDeadzone);
    return params;
}

bool ProfileHasEngine(const Settings::InputProfile& profile,
                      const std::function<bool(const std::string&)>& matches) {
    const auto has_engine = [&](const std::string& serialized) {
        if (serialized.empty()) {
            return false;
        }
        return matches(Common::ParamPackage(serialized).Get("engine", ""));
    };
    return std::any_of(profile.buttons.begin(), profile.buttons.end(), has_engine) ||
           std::any_of(profile.analogs.begin(), profile.analogs.end(), has_engine);
}

bool ProfileUsesController(const Settings::InputProfile& profile) {
    return ProfileHasEngine(profile, [](const std::string& engine) {
        if (engine == EngineName || engine == "gcpad") {
            return true;
        }
#ifdef HAVE_SDL2
        if (engine == "sdl") {
            return true;
        }
#endif
        return false;
    });
}

bool ProfileUsesGameController(const Settings::InputProfile& profile) {
    return ProfileHasEngine(profile, [](const std::string& engine) {
        return engine == EngineName;
    });
}

std::tuple<float, float> ApplyDeadzone(float x, float y, float deadzone) {
    if (deadzone <= 0.0f) {
        return std::make_tuple(x, y);
    }
    const float r = std::sqrt(x * x + y * y);
    if (r > deadzone) {
        return std::make_tuple(x / r * (r - deadzone) / (1.0f - deadzone),
                               y / r * (r - deadzone) / (1.0f - deadzone));
    }
    return std::make_tuple(0.0f, 0.0f);
}

class GameControllerJoystick;

struct ControllerEvent {
    std::shared_ptr<GameControllerJoystick> joystick;
    int index = 0;
    bool pressed = false;
};

/// Collects input transitions only while a configuration dialog is polling.
/// Gameplay reads the per-controller atomic state directly and queues no events.
class EventPump {
public:
    void StartButtons() {
        {
            std::lock_guard lock{mutex};
            button_events.clear();
        }
        button_polling.store(true, std::memory_order_release);
    }

    void StopButtons() {
        button_polling.store(false, std::memory_order_release);
        std::lock_guard lock{mutex};
        button_events.clear();
    }

    void StartAxes() {
        {
            std::lock_guard lock{mutex};
            axis_events.clear();
        }
        axis_polling.store(true, std::memory_order_release);
    }

    void StopAxes() {
        axis_polling.store(false, std::memory_order_release);
        std::lock_guard lock{mutex};
        axis_events.clear();
    }

    void PushButton(const std::shared_ptr<GameControllerJoystick>& joystick, Button button,
                    bool pressed) {
        if (!button_polling.load(std::memory_order_relaxed)) {
            return;
        }
        std::lock_guard lock{mutex};
        if (button_events.size() >= MaxEvents) {
            button_events.pop_front();
        }
        button_events.push_back({joystick, static_cast<int>(button), pressed});
    }

    void PushAxis(const std::shared_ptr<GameControllerJoystick>& joystick, Axis axis,
                  float value) {
        if (!axis_polling.load(std::memory_order_relaxed)) {
            return;
        }
        std::lock_guard lock{mutex};
        if (axis_events.size() >= MaxEvents) {
            axis_events.pop_front();
        }
        axis_events.push_back({joystick, static_cast<int>(axis)});
    }

    bool PopButton(ControllerEvent& event) {
        std::lock_guard lock{mutex};
        if (button_events.empty()) {
            return false;
        }
        event = std::move(button_events.front());
        button_events.pop_front();
        return true;
    }

    bool PopAxis(ControllerEvent& event) {
        std::lock_guard lock{mutex};
        if (axis_events.empty()) {
            return false;
        }
        event = std::move(axis_events.front());
        axis_events.pop_front();
        return true;
    }

private:
    static constexpr size_t MaxEvents = 64;
    std::atomic<bool> button_polling{false};
    std::atomic<bool> axis_polling{false};
    std::mutex mutex;
    std::deque<ControllerEvent> button_events;
    std::deque<ControllerEvent> axis_events;
};

void ClearButtonHandler(GCControllerButtonInput* input) {
    if (input) {
        input.valueChangedHandler = nil;
    }
}

class GameControllerJoystick : public std::enable_shared_from_this<GameControllerJoystick> {
public:
    GameControllerJoystick(std::string guid_, int port_) : guid(std::move(guid_)), port(port_) {
        for (auto& value : button_values) {
            value.store(0.0f, std::memory_order_relaxed);
        }
        for (auto& value : axis_values) {
            value.store(0.0f, std::memory_order_relaxed);
        }
    }

    const std::string& GetGUID() const {
        return guid;
    }

    int GetPort() const {
        return port;
    }

    bool IsConnected() const {
        return connected.load(std::memory_order_acquire);
    }

    bool GetButton(int button) const {
        if (button < 0 || button >= static_cast<int>(ButtonCount) || !IsConnected()) {
            return false;
        }
        return button_values[static_cast<size_t>(button)].load(std::memory_order_relaxed) >=
               PressedThreshold;
    }

    float GetAxis(int axis) const {
        if (axis < 0 || axis >= static_cast<int>(AxisCount) || !IsConnected()) {
            return 0.0f;
        }
        return axis_values[static_cast<size_t>(axis)].load(std::memory_order_relaxed);
    }

    std::tuple<float, float> GetAnalog(int axis_x, int axis_y) const {
        float x = GetAxis(axis_x);
        float y = GetAxis(axis_y);
        // Apple's y axis is positive up, which matches the Input::AnalogDevice contract.
        const float radius_squared = x * x + y * y;
        if (radius_squared > 1.0f) {
            const float radius = std::sqrt(radius_squared);
            x /= radius;
            y /= radius;
        }
        return std::make_tuple(x, y);
    }

    void Attach(GCController* controller, dispatch_queue_t queue, std::shared_ptr<EventPump> pump) {
        if (!controller.extendedGamepad) {
            return;
        }

        gc_controller = controller;
        event_pump = std::move(pump);
        controller.handlerQueue = queue;
        connected.store(true, std::memory_order_release);

        auto self = shared_from_this();
        const auto attach_button = [self](GCControllerButtonInput* input, Button button) {
            if (!input) {
                return;
            }
            self->button_values[static_cast<size_t>(button)].store(input.value,
                                                                   std::memory_order_relaxed);
            input.valueChangedHandler = ^(GCControllerButtonInput*, float value, BOOL) {
                self->OnButtonValue(button, value);
            };
        };
        const auto attach_stick = [self](GCControllerDirectionPad* stick, Axis x_axis,
                                         Axis y_axis) {
            if (!stick) {
                return;
            }
            self->axis_values[static_cast<size_t>(x_axis)].store(stick.xAxis.value,
                                                                 std::memory_order_relaxed);
            self->axis_values[static_cast<size_t>(y_axis)].store(stick.yAxis.value,
                                                                 std::memory_order_relaxed);
            stick.valueChangedHandler = ^(GCControllerDirectionPad*, float x, float y) {
                self->OnAxisValue(x_axis, x);
                self->OnAxisValue(y_axis, y);
            };
        };

        // Element values change on the handler queue, so read initial state there too.
        const auto attach_all = ^{
            GCExtendedGamepad* pad = controller.extendedGamepad;
            if (!pad) {
                return;
            }
            attach_button(pad.buttonA, Button::A);
            attach_button(pad.buttonB, Button::B);
            attach_button(pad.buttonX, Button::X);
            attach_button(pad.buttonY, Button::Y);
            attach_button(pad.leftShoulder, Button::L);
            attach_button(pad.rightShoulder, Button::R);
            attach_button(pad.leftTrigger, Button::ZL);
            attach_button(pad.rightTrigger, Button::ZR);
            attach_button(pad.dpad.up, Button::DpadUp);
            attach_button(pad.dpad.down, Button::DpadDown);
            attach_button(pad.dpad.left, Button::DpadLeft);
            attach_button(pad.dpad.right, Button::DpadRight);
            attach_button(pad.buttonMenu, Button::Start);
            attach_button(pad.buttonOptions, Button::Select);
            attach_button(pad.buttonHome, Button::Home);
            attach_button(pad.leftThumbstickButton, Button::LeftStick);
            attach_button(pad.rightThumbstickButton, Button::RightStick);
            attach_stick(pad.leftThumbstick, Axis::LeftX, Axis::LeftY);
            attach_stick(pad.rightThumbstick, Axis::RightX, Axis::RightY);
        };
        if (queue) {
            dispatch_sync(queue, attach_all);
        } else {
            attach_all();
        }
    }

    void Detach(dispatch_queue_t queue) {
        connected.store(false, std::memory_order_release);

        auto self = shared_from_this();
        const auto detach_all = ^{
            if (!self->gc_controller) {
                return;
            }
            GCExtendedGamepad* pad = self->gc_controller.extendedGamepad;
            if (pad) {
                pad.valueChangedHandler = nil;
                ClearButtonHandler(pad.buttonA);
                ClearButtonHandler(pad.buttonB);
                ClearButtonHandler(pad.buttonX);
                ClearButtonHandler(pad.buttonY);
                ClearButtonHandler(pad.leftShoulder);
                ClearButtonHandler(pad.rightShoulder);
                ClearButtonHandler(pad.leftTrigger);
                ClearButtonHandler(pad.rightTrigger);
                ClearButtonHandler(pad.dpad.up);
                ClearButtonHandler(pad.dpad.down);
                ClearButtonHandler(pad.dpad.left);
                ClearButtonHandler(pad.dpad.right);
                ClearButtonHandler(pad.buttonMenu);
                ClearButtonHandler(pad.buttonOptions);
                ClearButtonHandler(pad.buttonHome);
                ClearButtonHandler(pad.leftThumbstickButton);
                ClearButtonHandler(pad.rightThumbstickButton);
                if (pad.leftThumbstick) {
                    pad.leftThumbstick.valueChangedHandler = nil;
                }
                if (pad.rightThumbstick) {
                    pad.rightThumbstick.valueChangedHandler = nil;
                }
            }
        };
        if (queue) {
            // Clear handlers on their queue after callbacks that already started finish.
            dispatch_sync(queue, detach_all);
        } else {
            detach_all();
        }

        if (gc_controller) {
            gc_controller.handlerQueue = dispatch_get_main_queue();
            gc_controller = nil;
        }

        event_pump.reset();
        for (auto& value : button_values) {
            value.store(0.0f, std::memory_order_relaxed);
        }
        for (auto& value : axis_values) {
            value.store(0.0f, std::memory_order_relaxed);
        }
    }

private:
    void OnButtonValue(Button button, float value) {
        if (!connected.load(std::memory_order_acquire)) {
            return;
        }
        const size_t index = static_cast<size_t>(button);
        const float old = button_values[index].exchange(value, std::memory_order_relaxed);
        const bool was_pressed = old >= PressedThreshold;
        const bool is_pressed = value >= PressedThreshold;
        if (was_pressed != is_pressed && event_pump) {
            event_pump->PushButton(shared_from_this(), button, is_pressed);
        }
    }

    void OnAxisValue(Axis axis, float value) {
        if (!connected.load(std::memory_order_acquire)) {
            return;
        }
        const float clamped = std::clamp(value, -1.0f, 1.0f);
        const size_t index = static_cast<size_t>(axis);
        const float old = axis_values[index].exchange(clamped, std::memory_order_relaxed);
        if (std::abs(clamped) >= AxisTriggerThreshold &&
            std::abs(old) < AxisTriggerThreshold && event_pump) {
            event_pump->PushAxis(shared_from_this(), axis, clamped);
        }
    }

    std::string guid;
    int port;
    std::atomic<bool> connected{false};
    std::array<std::atomic<float>, ButtonCount> button_values;
    std::array<std::atomic<float>, AxisCount> axis_values;
    __strong GCController* gc_controller = nil;
    std::shared_ptr<EventPump> event_pump;
};

struct JoystickList {
    mutable std::mutex mutex;
    std::vector<std::shared_ptr<GameControllerJoystick>> joysticks;
};

class GCButton final : public Input::ButtonDevice {
public:
    GCButton(std::shared_ptr<JoystickList> joysticks_, int button_, int port_ = -1)
        : joysticks(std::move(joysticks_)), button(button_), port(port_) {}

    bool GetStatus() const override {
        if (!joysticks) {
            return false;
        }
        std::lock_guard lock{joysticks->mutex};
        const auto& list = joysticks->joysticks;
        if (port >= 0) {
            return static_cast<size_t>(port) < list.size() && list[port] &&
                   list[port]->GetButton(button);
        }
        for (const auto& joystick : list) {
            if (joystick && joystick->GetButton(button)) {
                return true;
            }
        }
        return false;
    }

private:
    std::shared_ptr<JoystickList> joysticks;
    int button;
    int port;
};

class GCAnalog final : public Input::AnalogDevice {
public:
    GCAnalog(std::shared_ptr<JoystickList> joysticks_, int axis_x_, int axis_y_, float deadzone_,
             int port_ = -1)
        : joysticks(std::move(joysticks_)), axis_x(axis_x_), axis_y(axis_y_), deadzone(deadzone_),
          port(port_) {}

    std::tuple<float, float> GetStatus() const override {
        if (!joysticks || axis_x < 0 || axis_x >= static_cast<int>(AxisCount) || axis_y < 0 ||
            axis_y >= static_cast<int>(AxisCount)) {
            return std::make_tuple(0.0f, 0.0f);
        }
        std::lock_guard lock{joysticks->mutex};
        const auto& list = joysticks->joysticks;
        if (port >= 0) {
            if (static_cast<size_t>(port) >= list.size() || !list[port]) {
                return std::make_tuple(0.0f, 0.0f);
            }
            const auto [x, y] = list[port]->GetAnalog(axis_x, axis_y);
            return ApplyDeadzone(x, y, deadzone);
        }

        float r_max = 0.0f;
        float x_max = 0.0f;
        float y_max = 0.0f;
        for (const auto& joystick : list) {
            if (!joystick) {
                continue;
            }
            const auto [x, y] = joystick->GetAnalog(axis_x, axis_y);
            const float r = std::sqrt(x * x + y * y);
            if (r > r_max) {
                x_max = x;
                y_max = y;
                r_max = r;
            }
        }
        return ApplyDeadzone(x_max, y_max, deadzone);
    }

private:
    std::shared_ptr<JoystickList> joysticks;
    int axis_x;
    int axis_y;
    float deadzone;
    int port;
};

class GCButtonPoller final : public Polling::DevicePoller {
public:
    explicit GCButtonPoller(std::shared_ptr<EventPump> pump_) : pump(std::move(pump_)) {}

    void Start() override {
        pump->StartButtons();
    }

    void Stop() override {
        pump->StopButtons();
    }

    Common::ParamPackage GetNextInput() override {
        ControllerEvent event;
        while (pump->PopButton(event)) {
            if (!event.joystick || !event.joystick->IsConnected()) {
                continue;
            }
            auto params = MakeButtonParam(event.joystick->GetGUID(), event.joystick->GetPort(),
                                          static_cast<Button>(event.index));
            if (event.pressed) {
                params.Set("down", "1");
            }
            return params;
        }
        return {};
    }

private:
    std::shared_ptr<EventPump> pump;
};

class GCAnalogPoller final : public Polling::DevicePoller {
public:
    explicit GCAnalogPoller(std::shared_ptr<EventPump> pump_) : pump(std::move(pump_)) {}

    void Start() override {
        pending_joystick.reset();
        pending_stick = -1;
        seen_x = false;
        seen_y = false;
        pump->StartAxes();
    }

    void Stop() override {
        pump->StopAxes();
        pending_joystick.reset();
        pending_stick = -1;
        seen_x = false;
        seen_y = false;
    }

    Common::ParamPackage GetNextInput() override {
        ControllerEvent event;
        while (pump->PopAxis(event)) {
            if (!event.joystick || !event.joystick->IsConnected()) {
                continue;
            }
            const Axis axis = static_cast<Axis>(event.index);
            if (axis != Axis::LeftX && axis != Axis::LeftY && axis != Axis::RightX &&
                axis != Axis::RightY) {
                continue;
            }
            const bool left = axis == Axis::LeftX || axis == Axis::LeftY;
            const int stick = left ? 0 : 1;
            if (pending_joystick != event.joystick || pending_stick != stick) {
                pending_joystick = event.joystick;
                pending_stick = stick;
                seen_x = false;
                seen_y = false;
            }
            if (axis == Axis::LeftX || axis == Axis::RightX) {
                seen_x = true;
            } else {
                seen_y = true;
            }
            if (seen_x && seen_y) {
                const Axis axis_x = left ? Axis::LeftX : Axis::RightX;
                const Axis axis_y = left ? Axis::LeftY : Axis::RightY;
                auto params = MakeAnalogParam(event.joystick->GetGUID(),
                                              event.joystick->GetPort(), axis_x, axis_y);
                pending_joystick.reset();
                pending_stick = -1;
                seen_x = false;
                seen_y = false;
                return params;
            }
        }
        return {};
    }

private:
    std::shared_ptr<EventPump> pump;
    std::shared_ptr<GameControllerJoystick> pending_joystick;
    int pending_stick = -1;
    bool seen_x = false;
    bool seen_y = false;
};

class GCButtonFactory;
class GCAnalogFactory;

class GameControllerState final : public State {
public:
    explicit GameControllerState(std::function<void()> profile_changed_callback_);
    ~GameControllerState() override;

    Pollers GetPollers(Polling::DeviceType type) override;

    std::shared_ptr<JoystickList> GetJoysticksByGUID(const std::string& guid);

private:
    void OnControllerConnected(GCController* controller);
    void OnControllerDisconnected(GCController* controller);
    void AutoConfigureProfileIfNeeded(GCController* controller,
                                      const std::shared_ptr<GameControllerJoystick>& joystick);

    std::function<void()> profile_changed_callback;
    std::shared_ptr<EventPump> event_pump;
    std::shared_ptr<std::atomic<GameControllerState*>> alive_token;
    dispatch_queue_t handler_queue = nullptr;
    __strong id connect_observer = nil;
    __strong id disconnect_observer = nil;
    std::mutex map_mutex;
    std::unordered_map<std::string, std::shared_ptr<JoystickList>> joystick_map;
    std::shared_ptr<JoystickList> all_joysticks = std::make_shared<JoystickList>();
    std::unordered_map<const void*, std::shared_ptr<GameControllerJoystick>> controller_map;
    std::shared_ptr<GCButtonFactory> button_factory;
    std::shared_ptr<GCAnalogFactory> analog_factory;
};

class GCButtonFactory final : public Input::Factory<Input::ButtonDevice> {
public:
    explicit GCButtonFactory(GameControllerState& state_) : state(state_) {}

    std::unique_ptr<Input::ButtonDevice> Create(const Common::ParamPackage& params) override {
        const std::string maptype = params.Get("maptype", "guid+port");
        const int port = maptype == "guid+port" ? params.Get("port", -1) : -1;
        const std::string guid = maptype == "all" ? "" : params.Get("guid", "");
        const int button = params.Get("button", -1);
        auto joysticks = state.GetJoysticksByGUID(guid);
        return std::make_unique<GCButton>(std::move(joysticks), button, port);
    }

private:
    GameControllerState& state;
};

class GCAnalogFactory final : public Input::Factory<Input::AnalogDevice> {
public:
    explicit GCAnalogFactory(GameControllerState& state_) : state(state_) {}

    std::unique_ptr<Input::AnalogDevice> Create(const Common::ParamPackage& params) override {
        const std::string maptype = params.Get("maptype", "guid+port");
        const std::string guid = maptype == "all" ? "" : params.Get("guid", "0");
        const int axis_x = params.Get("axis_x", static_cast<int>(Axis::LeftX));
        const int axis_y = params.Get("axis_y", static_cast<int>(Axis::LeftY));
        const int port = maptype == "guid+port" ? params.Get("port", -1) : -1;
        const float deadzone = std::clamp(params.Get("deadzone", DefaultDeadzone), 0.0f, 0.99f);
        auto joysticks = state.GetJoysticksByGUID(guid);
        return std::make_unique<GCAnalog>(std::move(joysticks), axis_x, axis_y, deadzone, port);
    }

private:
    GameControllerState& state;
};

GameControllerState::GameControllerState(std::function<void()> profile_changed_callback_)
    : profile_changed_callback(std::move(profile_changed_callback_)),
      event_pump(std::make_shared<EventPump>()),
      alive_token(std::make_shared<std::atomic<GameControllerState*>>(this)) {
    using namespace Input;

    handler_queue = dispatch_queue_create("org.azahar.GameController", DISPATCH_QUEUE_SERIAL);

    button_factory = std::make_shared<GCButtonFactory>(*this);
    analog_factory = std::make_shared<GCAnalogFactory>(*this);
    RegisterFactory<ButtonDevice>(EngineName, button_factory);
    RegisterFactory<AnalogDevice>(EngineName, analog_factory);

    const auto alive = alive_token;
    connect_observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:GCControllerDidConnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* note) {
                    auto* state = alive->load(std::memory_order_acquire);
                    GCController* controller = (GCController*)note.object;
                    if (state && controller) {
                        state->OnControllerConnected(controller);
                    }
                }];
    disconnect_observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:GCControllerDidDisconnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification* note) {
                    auto* state = alive->load(std::memory_order_acquire);
                    GCController* controller = (GCController*)note.object;
                    if (state && controller) {
                        state->OnControllerDisconnected(controller);
                    }
                }];

    for (GCController* controller in [GCController controllers]) {
        OnControllerConnected(controller);
    }
}

GameControllerState::~GameControllerState() {
    if (alive_token) {
        alive_token->store(nullptr, std::memory_order_release);
    }
    if (connect_observer) {
        [[NSNotificationCenter defaultCenter] removeObserver:connect_observer];
        connect_observer = nil;
    }
    if (disconnect_observer) {
        [[NSNotificationCenter defaultCenter] removeObserver:disconnect_observer];
        disconnect_observer = nil;
    }

    std::vector<std::shared_ptr<GameControllerJoystick>> connected;
    {
        std::lock_guard lock{map_mutex};
        connected.reserve(controller_map.size());
        for (auto& [key, joystick] : controller_map) {
            connected.push_back(joystick);
        }
        controller_map.clear();
    }
    for (auto& joystick : connected) {
        joystick->Detach(handler_queue);
    }

    Input::UnregisterFactory<Input::ButtonDevice>(EngineName);
    Input::UnregisterFactory<Input::AnalogDevice>(EngineName);
    button_factory.reset();
    analog_factory.reset();
}

void GameControllerState::OnControllerConnected(GCController* controller) {
    if (!controller || !controller.extendedGamepad) {
        return;
    }

    const void* key = (__bridge const void*)controller;
    std::shared_ptr<GameControllerJoystick> joystick;
    {
        std::lock_guard lock{map_mutex};
        if (controller_map.contains(key)) {
            return;
        }
        const std::string guid = MakeGUID(controller);
        auto& guid_list = joystick_map[guid];
        if (!guid_list) {
            guid_list = std::make_shared<JoystickList>();
        }
        bool reused = false;
        {
            std::lock_guard list_lock{guid_list->mutex};
            for (auto& candidate : guid_list->joysticks) {
                if (candidate && !candidate->IsConnected()) {
                    joystick = candidate;
                    reused = true;
                    break;
                }
            }
            if (!joystick) {
                joystick = std::make_shared<GameControllerJoystick>(
                    guid, static_cast<int>(guid_list->joysticks.size()));
                guid_list->joysticks.push_back(joystick);
            }
        }
        if (!reused) {
            std::lock_guard list_lock{all_joysticks->mutex};
            all_joysticks->joysticks.push_back(joystick);
        }
        controller_map.emplace(key, joystick);
    }

    joystick->Attach(controller, handler_queue, event_pump);
    const std::string vendor = controller.vendorName ? controller.vendorName.UTF8String : "";
    LOG_DEBUG(Input, "GameController connected: {} (guid {}, port {})", vendor,
              joystick->GetGUID(), joystick->GetPort());
    AutoConfigureProfileIfNeeded(controller, joystick);
}

void GameControllerState::OnControllerDisconnected(GCController* controller) {
    if (!controller) {
        return;
    }
    const void* key = (__bridge const void*)controller;
    std::shared_ptr<GameControllerJoystick> joystick;
    {
        std::lock_guard lock{map_mutex};
        const auto it = controller_map.find(key);
        if (it == controller_map.end()) {
            return;
        }
        joystick = std::move(it->second);
        controller_map.erase(it);
    }
    joystick->Detach(handler_queue);
    LOG_DEBUG(Input, "GameController disconnected (guid {}, port {})", joystick->GetGUID(),
              joystick->GetPort());
}

void GameControllerState::AutoConfigureProfileIfNeeded(
    GCController* controller, const std::shared_ptr<GameControllerJoystick>& joystick) {
    auto& settings = Settings::values;
    if (ProfileUsesController(settings.current_input_profile)) {
        return;
    }
    GCExtendedGamepad* pad = controller.extendedGamepad;
    if (!pad) {
        return;
    }

    const auto existing = std::find_if(
        settings.input_profiles.begin(), settings.input_profiles.end(),
        [](const Settings::InputProfile& profile) { return ProfileUsesGameController(profile); });
    if (existing != settings.input_profiles.end()) {
        const int index = static_cast<int>(existing - settings.input_profiles.begin());
        Settings::LoadProfile(index);
        LOG_INFO(Input, "Using GameController input profile '{}'",
                 settings.current_input_profile.name);
        if (profile_changed_callback) {
            profile_changed_callback();
        }
        return;
    }

    // Keep the user's existing bindings intact and add a dedicated controller profile instead.
    Settings::InputProfile profile = settings.current_input_profile;
    std::string name = "Game Controller";
    for (int suffix = 2;
         std::any_of(settings.input_profiles.begin(), settings.input_profiles.end(),
                     [&name](const Settings::InputProfile& existing_profile) {
                         return existing_profile.name == name;
                     });
         ++suffix) {
        name = fmt::format("Game Controller {}", suffix);
    }
    profile.name = std::move(name);

    const std::string guid = joystick->GetGUID();
    const int port = joystick->GetPort();
    const auto bind_button = [&](Button button) {
        auto params = MakeButtonParam(guid, port, button);
        params.Set("maptype", "all");
        return params.Serialize();
    };
    const auto bind_analog = [&](Axis axis_x, Axis axis_y) {
        auto params = MakeAnalogParam(guid, port, axis_x, axis_y);
        params.Set("maptype", "all");
        return params.Serialize();
    };

    profile.buttons[Settings::NativeButton::A] = bind_button(Button::B);
    profile.buttons[Settings::NativeButton::B] = bind_button(Button::A);
    profile.buttons[Settings::NativeButton::X] = bind_button(Button::Y);
    profile.buttons[Settings::NativeButton::Y] = bind_button(Button::X);
    profile.buttons[Settings::NativeButton::Up] = bind_button(Button::DpadUp);
    profile.buttons[Settings::NativeButton::Down] = bind_button(Button::DpadDown);
    profile.buttons[Settings::NativeButton::Left] = bind_button(Button::DpadLeft);
    profile.buttons[Settings::NativeButton::Right] = bind_button(Button::DpadRight);
    profile.buttons[Settings::NativeButton::L] = bind_button(Button::L);
    profile.buttons[Settings::NativeButton::R] = bind_button(Button::R);
    profile.buttons[Settings::NativeButton::ZL] = bind_button(Button::ZL);
    profile.buttons[Settings::NativeButton::ZR] = bind_button(Button::ZR);
    profile.buttons[Settings::NativeButton::Start] = bind_button(Button::Start);
    if (pad.buttonOptions) {
        profile.buttons[Settings::NativeButton::Select] = bind_button(Button::Select);
    }
    if (pad.buttonHome) {
        profile.buttons[Settings::NativeButton::Home] = bind_button(Button::Home);
    }
    profile.analogs[Settings::NativeAnalog::CirclePad] = bind_analog(Axis::LeftX, Axis::LeftY);
    profile.analogs[Settings::NativeAnalog::CStick] = bind_analog(Axis::RightX, Axis::RightY);
    profile.maptype = Settings::InputMappingType::AllControllers;

    settings.input_profiles.push_back(std::move(profile));
    const int profile_index = static_cast<int>(settings.input_profiles.size()) - 1;
    Settings::LoadProfile(profile_index);
    LOG_INFO(Input, "Auto-configured GameController input profile '{}'",
             settings.current_input_profile.name);
    if (profile_changed_callback) {
        profile_changed_callback();
    }
}

State::Pollers GameControllerState::GetPollers(Polling::DeviceType type) {
    State::Pollers pollers;
    switch (type) {
    case Polling::DeviceType::Button:
        pollers.emplace_back(std::make_unique<GCButtonPoller>(event_pump));
        break;
    case Polling::DeviceType::Analog:
        pollers.emplace_back(std::make_unique<GCAnalogPoller>(event_pump));
        break;
    case Polling::DeviceType::Touchpad:
        break;
    }
    return pollers;
}

std::shared_ptr<JoystickList> GameControllerState::GetJoysticksByGUID(const std::string& guid) {
    if (guid.empty() || guid == "0") {
        return all_joysticks;
    }
    std::lock_guard lock{map_mutex};
    const auto it = joystick_map.find(guid);
    if (it != joystick_map.end()) {
        return it->second;
    }
    // Keep an empty list so devices created before a controller connects see it later.
    auto list = std::make_shared<JoystickList>();
    joystick_map.emplace(guid, list);
    return list;
}

} // namespace

Common::ParamPackage GetButtonBind(const Common::ParamPackage& params, int button) {
    if (button < 0 || button >= Settings::NativeButton::NumButtons) {
        return {};
    }
    const Button mapped = NativeToButton[static_cast<size_t>(button)];
    if (mapped == Button::NumButtons) {
        return {};
    }
    return MakeButtonParam(params.Get("guid", "0"), params.Get("port", 0), mapped);
}

Common::ParamPackage GetAnalogBind(const Common::ParamPackage& params, int analog) {
    Axis axis_x;
    Axis axis_y;
    if (analog == Settings::NativeAnalog::CirclePad) {
        axis_x = Axis::LeftX;
        axis_y = Axis::LeftY;
    } else if (analog == Settings::NativeAnalog::CStick) {
        axis_x = Axis::RightX;
        axis_y = Axis::RightY;
    } else {
        LOG_WARNING(Input, "analog value out of range {}", analog);
        return {};
    }
    return MakeAnalogParam(params.Get("guid", "0"), params.Get("port", 0), axis_x, axis_y);
}

std::unique_ptr<State> Init(std::function<void()> profile_changed_callback) {
    return std::make_unique<GameControllerState>(std::move(profile_changed_callback));
}

} // namespace InputCommon::GameController
