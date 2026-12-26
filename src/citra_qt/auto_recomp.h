// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.
#pragma once

#include "common/common_types.h"

class QObject;
class QStatusBar;
class QString;
namespace Core {
class System;
}

void StartAutoRecomp(Core::System& system, QObject& session, QStatusBar& status,
                     const QString& filename, u64 title_id);
