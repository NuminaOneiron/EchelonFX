#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>
#include <cstdio>
#include <cwchar>
#include <string>
#include <vector>

#pragma comment(lib, "Psapi.lib")

static std::wstring quoteArgument(const std::wstring& value) {
    if (!value.empty() && value.find_first_of(L" \t\n\v\"") == std::wstring::npos) return value;
    std::wstring out = L"\"";
    size_t slashes = 0;
    for (wchar_t c : value) {
        if (c == L'\\') { ++slashes; continue; }
        if (c == L'"') {
            out.append(slashes * 2 + 1, L'\\');
            out.push_back(L'"');
            slashes = 0;
            continue;
        }
        out.append(slashes, L'\\');
        slashes = 0;
        out.push_back(c);
    }
    out.append(slashes * 2, L'\\');
    out.push_back(L'"');
    return out;
}

static int selfTest() {
    PROCESS_MEMORY_COUNTERS_EX counters{};
    counters.cb = sizeof(counters);
    if (!GetProcessMemoryInfo(GetCurrentProcess(), reinterpret_cast<PPROCESS_MEMORY_COUNTERS>(&counters), sizeof(counters))) {
        std::fwprintf(stderr, L"GetProcessMemoryInfo failed: %lu\n", GetLastError());
        return 1;
    }
    std::wprintf(L"{\"peakRssBytes\":%llu,\"peakCommitBytes\":%llu}\n",
        static_cast<unsigned long long>(counters.PeakWorkingSetSize),
        static_cast<unsigned long long>(counters.PeakPagefileUsage));
    return 0;
}

int wmain(int argc, wchar_t** argv) {
    if (argc == 2 && std::wcscmp(argv[1], L"--self-test") == 0) return selfTest();
    if (argc < 5 || std::wcscmp(argv[1], L"--report") != 0 || std::wcscmp(argv[3], L"--") != 0) {
        std::fwprintf(stderr, L"usage: harness-process-profiler.exe --report <json-path> -- <program> [args...]\n");
        return 64;
    }

    const std::wstring reportPath = argv[2];
    std::wstring command = quoteArgument(argv[4]);
    for (int i = 5; i < argc; ++i) {
        command.push_back(L' ');
        command += quoteArgument(argv[i]);
    }
    std::vector<wchar_t> mutableCommand(command.begin(), command.end());
    mutableCommand.push_back(L'\0');

    HANDLE job = CreateJobObjectW(nullptr, nullptr);
    if (!job) {
        std::fwprintf(stderr, L"CreateJobObject failed: %lu\n", GetLastError());
        return 70;
    }
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) {
        std::fwprintf(stderr, L"SetInformationJobObject failed: %lu\n", GetLastError());
        CloseHandle(job);
        return 70;
    }

    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    startup.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
    startup.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    PROCESS_INFORMATION process{};
    const BOOL created = CreateProcessW(
        argv[4], mutableCommand.data(), nullptr, nullptr, TRUE,
        CREATE_SUSPENDED | CREATE_NO_WINDOW, nullptr, nullptr, &startup, &process);
    if (!created) {
        std::fwprintf(stderr, L"CreateProcess failed: %lu\n", GetLastError());
        CloseHandle(job);
        return 71;
    }
    if (!AssignProcessToJobObject(job, process.hProcess)) {
        const DWORD error = GetLastError();
        TerminateProcess(process.hProcess, 72);
        WaitForSingleObject(process.hProcess, INFINITE);
        std::fwprintf(stderr, L"HARNESS_PROFILE_UNAVAILABLE: AssignProcessToJobObject failed: %lu\n", error);
        CloseHandle(process.hThread);
        CloseHandle(process.hProcess);
        CloseHandle(job);
        return 78;
    }
    if (ResumeThread(process.hThread) == static_cast<DWORD>(-1)) {
        const DWORD error = GetLastError();
        TerminateJobObject(job, 73);
        std::fwprintf(stderr, L"ResumeThread failed: %lu\n", error);
        CloseHandle(process.hThread);
        CloseHandle(process.hProcess);
        CloseHandle(job);
        return 73;
    }

    WaitForSingleObject(process.hProcess, INFINITE);
    DWORD childExit = 1;
    GetExitCodeProcess(process.hProcess, &childExit);
    PROCESS_MEMORY_COUNTERS_EX counters{};
    counters.cb = sizeof(counters);
    const BOOL sampled = GetProcessMemoryInfo(
        process.hProcess, reinterpret_cast<PPROCESS_MEMORY_COUNTERS>(&counters), sizeof(counters));
    if (!sampled) {
        std::fwprintf(stderr, L"GetProcessMemoryInfo failed: %lu\n", GetLastError());
    } else {
        char json[256]{};
        const int jsonLength = std::snprintf(json, sizeof(json),
            "{\"peakRssBytes\":%llu,\"peakCommitBytes\":%llu}\n",
            static_cast<unsigned long long>(counters.PeakWorkingSetSize),
            static_cast<unsigned long long>(counters.PeakPagefileUsage));
        HANDLE report = CreateFileW(reportPath.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
            FILE_ATTRIBUTE_TEMPORARY, nullptr);
        if (report != INVALID_HANDLE_VALUE) {
            DWORD written = 0;
            if (jsonLength > 0) WriteFile(report, json, static_cast<DWORD>(jsonLength), &written, nullptr);
            CloseHandle(report);
        }
    }

    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    CloseHandle(job);
    return static_cast<int>(childExit);
}
