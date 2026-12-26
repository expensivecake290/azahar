// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <atomic>
#include <csignal>
#include <memory>
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QLabel>
#include <QLockFile>
#include <QProcess>
#include <QStatusBar>
#include <QTemporaryDir>
#include <QTimer>
#include <QtConcurrent/QtConcurrentRun>
#include <unistd.h>
#include "citra_qt/auto_recomp.h"
#include "common/file_util.h"
#include "common/logging/log.h"
#include "common/settings.h"
#include "core/arm/recomp/library.h"
#include "core/core.h"
#include "core/loader/loader.h"

namespace {
using Library = Core::Recomp::Library;

// A job belongs to one EmuThread. The worker never touches the running System.
struct Job {
    std::atomic_bool cancelled{};
    std::atomic_bool ready{};
    std::shared_ptr<Library> library;
};

QByteArray Digest(const QString& path, const Job& job) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    QByteArray chunk(1024 * 1024, Qt::Uninitialized);
    while (!job.cancelled.load()) {
        const auto size = file.read(chunk.data(), chunk.size());
        if (size < 0)
            return {};
        if (size == 0)
            return hash.result().toHex();
        hash.addData(QByteArrayView(chunk.constData(), size));
    }
    return {};
}

bool Compile(const QString& tool, const QString& rom, const QString& dir, const Job& job) {
    QProcess process;
    process.setProcessChannelMode(QProcess::MergedChannels);
    process.setChildProcessModifier([] {
        // Keep Clang and its children in a separate group for cancellation.
        ::setpgid(0, 0);
        ::nice(10);
    });
    process.start(tool, {rom, dir});
    if (!process.waitForStarted()) {
        LOG_WARNING(Frontend, "Cannot start azahar-recomp: {}",
                    process.errorString().toStdString());
        return false;
    }
    while (!process.waitForFinished(150) && process.state() != QProcess::NotRunning) {
        if (job.cancelled.load()) {
            const auto pid = static_cast<pid_t>(process.processId());
            if (pid > 1 && ::getpgid(pid) == pid)
                ::kill(-pid, SIGKILL);
            process.kill();
            process.waitForFinished();
            return false;
        }
    }
    const auto output = process.readAll().trimmed().toStdString();
    if (process.exitStatus() != QProcess::NormalExit || process.exitCode() != 0) {
        LOG_WARNING(Frontend, "3dsrecomp compilation failed: {}", output);
        return false;
    }
    LOG_INFO(Frontend, "3dsrecomp: {}", output);
    return true;
}

std::shared_ptr<Library> Prepare(const QString& tool, const QString& rom, const QString& cache,
                                 u64 title_id, const Job& job) {
    // Only accept plain game images. The loader can also unwrap compressed files
    // and bundles which the external compiler cannot read.
    QFile file(rom);
    if (!file.open(QIODevice::ReadOnly) || !file.seek(0x100))
        return {};
    const auto magic = file.read(4);
    file.close();
    if (magic != "NCSD" && magic != "NCCH")
        return {};

    const QFileInfo original(rom);
    const auto modified = original.lastModified();
    const auto size = original.size();
    const auto compiler_hash = Digest(tool, job);
    const auto game_hash = Digest(rom, job);
    if (compiler_hash.isEmpty() || game_hash.isEmpty())
        return {};
    const QDir root(cache + QLatin1Char('/') + QString::fromLatin1(compiler_hash));
    if (!root.mkpath(QStringLiteral(".")))
        return {};
    const QString dest = root.filePath(QString::fromLatin1(game_hash));
    const QString name = QStringLiteral("%1").arg(title_id, 16, 16, QLatin1Char('0')).toUpper() +
                         QStringLiteral(".dylib");
    const QString library = QDir(dest).filePath(name);
    if (QFileInfo(dest).isSymLink() || QFileInfo(root.absolutePath()).isSymLink())
        return {};
    QLockFile lock(dest + QStringLiteral(".lock"));
    lock.setStaleLockTime(0);
    while (!lock.tryLock(200)) {
        if (job.cancelled.load() || lock.error() != QLockFile::LockFailedError)
            return {};
    }

    // Never search game folders for native code. Check the complete cached
    // library before dlopen, which can execute native initializers.
    QFile receipt(library + QStringLiteral(".sha256"));
    if (!QFileInfo(library).isSymLink() && receipt.open(QIODevice::ReadOnly)) {
        const auto expected = receipt.read(65);
        receipt.close();
        if (expected.size() == 64 && Digest(library, job) == expected) {
            if (auto loaded = Library::Open(library.toStdString())) {
                LOG_INFO(Frontend, "3dsrecomp cache hit for {:016X}", title_id);
                return loaded;
            }
        }
    }
    if (job.cancelled.load())
        return {};
    LOG_INFO(Frontend, "Building 3dsrecomp library for {:016X}", title_id);
    QTemporaryDir work(root.filePath(QStringLiteral("build-XXXXXX")));
    if (!work.isValid() || !Compile(tool, rom, work.path(), job) || job.cancelled.load())
        return {};

    const QFileInfo current(rom);
    if (current.lastModified() != modified || current.size() != size)
        return {};
    const QString result = work.filePath(name);
    const auto checksum = Digest(result, job);
    if (checksum.isEmpty() || job.cancelled.load() || !QDir().mkpath(dest) ||
        QFileInfo(dest).isSymLink())
        return {};
    // Only replace these two files in this game's private cache after successful compilation.
    QFile::remove(receipt.fileName());
    QFile::remove(library);
    if (!QFile::rename(result, library) ||
        !receipt.open(QIODevice::WriteOnly | QIODevice::NewOnly) ||
        receipt.write(checksum) != checksum.size() || !receipt.flush())
        return {};
    return Library::Open(library.toStdString());
}
} // namespace

void StartAutoRecomp(Core::System& system, QObject& session, QStatusBar& status,
                     const QString& filename, u64 title_id) {
    const auto type = system.GetAppLoader().GetFileType();
    if ((type != Loader::FileType::CCI && type != Loader::FileType::CXI) ||
        (title_id >> 32) != 0x00040000 || !Settings::values.use_cpu_jit ||
        Settings::values.use_gdbstub || Settings::values.cpu_clock_percentage.GetValue() != 100 ||
        !qEnvironmentVariableIsEmpty("AZAHAR_3DSRECOMP"))
        return;

    const auto tool = QDir(QCoreApplication::applicationDirPath())
                          .absoluteFilePath(QStringLiteral("../Helpers/azahar-recomp"));
    if (!QFileInfo(tool).isExecutable()) {
        LOG_WARNING(Frontend, "No bundled azahar-recomp tool. Keeping Dynarmic enabled.");
        return;
    }
    const auto cache = QString::fromStdString(FileUtil::GetUserPath(FileUtil::UserPath::CacheDir)) +
                       QStringLiteral("3dsrecomp");
    const auto rom = QFileInfo(filename).absoluteFilePath();
    auto job = std::make_shared<Job>();
    // Keep this callback registered across CPU recreation on reset or state load.
    const auto id = system.RegisterWork(Core::WorkPoint::CpuSlice, [&system, job] {
        if (job->ready.load(std::memory_order_acquire))
            Core::Recomp::Attach(system, job->library);
    });
    QObject::connect(&session, &QObject::destroyed, [&system, job, id] {
        job->cancelled.store(true);
        system.UnregisterWork(id);
    });

    auto* label = new QLabel(QObject::tr("Preparing AOT"), &status);
    status.addPermanentWidget(label);
    QObject::connect(&session, &QObject::destroyed, label, &QObject::deleteLater);
    auto* watcher = new QFutureWatcher<bool>(&session);
    auto* check = new QTimer(&session);
    QObject::connect(check, &QTimer::timeout, label, [job, label, check] {
        if (job->library->HasExecuted()) {
            label->setText(QObject::tr("AOT active"));
            check->stop();
        }
    });
    QObject::connect(watcher, &QFutureWatcher<bool>::finished, label, [watcher, label, check] {
        if (watcher->result()) {
            label->setText(QObject::tr("AOT ready"));
            check->start(1000);
        } else {
            label->setText(QObject::tr("Dynarmic"));
        }
    });
    watcher->setFuture(QtConcurrent::run([job, tool, rom, cache, title_id] {
        auto library = Prepare(tool, rom, cache, title_id, *job);
        if (job->cancelled.load())
            return false;
        if (!library) {
            LOG_WARNING(Frontend, "3dsrecomp unavailable for {:016X}, keeping Dynarmic", title_id);
            return false;
        }
        job->library = std::move(library);
        job->ready.store(true, std::memory_order_release);
        return true;
    }));
}
