"""Verify the production sandbox's preference IPC and isolation without an API call."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
binary = str(Path(sys.argv[1]).resolve())
source = "".join(file.read_text() for file in sorted((root / "Sources/AIReviewerWatcher").glob("*.swift")))

def function(name):
    start = source.index("\nfunc " + name + "(") + 1
    return source[start:source.index("\n}\n", start) + 3]

with tempfile.TemporaryDirectory(prefix="ai-reviewer-sandbox-") as temporary:
    directory = Path(temporary).resolve()
    swift = directory / "profile.swift"
    swift.write_text("import Foundation\n" + function("sandboxPath") + function("sandboxString")
                     + function("sandboxProfile")
                     + function("sanitizedCodexLogTail") + """
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let log = directory.appendingPathComponent("startup.log")
try "Error: Failed to synchronize managed preferences (code -32600)".write(to: log, atomically: true, encoding: .utf8)
precondition(sanitizedCodexLogTail(logURL: log) == "Codex could not synchronize macOS managed preferences during startup.")
try "Unknown error with sensitive content".write(to: log, atomically: true, encoding: .utf8)
precondition(sanitizedCodexLogTail(logURL: log) == nil)
print(sandboxProfile(projectURL: URL(fileURLWithPath: CommandLine.arguments[2]), runURL: directory,
                    authHomeURL: directory, outputURL: directory,
                    logURL: directory, extraReadSubpaths: [CommandLine.arguments[3]]))
""")
    # The copy of the project, which a run shares with others and may only read.
    project = Path(tempfile.mkdtemp(prefix="ai-reviewer-project-")).resolve()
    (project / "file.txt").write_text("from the commit")
    (project / "large.txt").write_text("the same line many times over\n" * 40_000)
    generator = directory / "profile"
    subprocess.run(["swiftc", str(swift), "-o", str(generator)], check=True)
    profile = directory / "sandbox.sb"
    profile.write_text(subprocess.check_output([str(generator), str(directory), str(project), str(Path(binary).parents[2])], text=True))
    native = directory / "shm.c"
    native.write_text("""
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    if (!strcmp(argv[1], "delete")) return shm_unlink(argv[2]) < 0;
    int flags = !strcmp(argv[1], "create") ? O_CREAT | O_EXCL | O_RDWR :
                !strcmp(argv[1], "write") ? O_RDWR : O_RDONLY;
    int fd = shm_open(argv[2], flags, 0600);
    if (fd < 0) return 1;
    close(fd);
    return 0;
}
""")
    helper = directory / "shm"
    subprocess.run(["clang", str(native), "-o", str(helper)], check=True)
    names = [f"/cfprefs_test_{os.getpid()}", f"/other_test_{os.getpid()}"]
    created = []
    try:
        for name in names:
            subprocess.run([str(helper), "create", name], check=True)
            created.append(name)
        def probe(action, name):
            return subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile),
                                   str(helper), action, name], capture_output=True).returncode
        assert probe("read", names[0]) == 0, "CFPreferences IPC read must work"
        assert probe("write", names[0]) != 0, "CFPreferences IPC write must remain denied"
        assert probe("read", names[1]) != 0, "Unrelated IPC must remain denied"
        result = subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile),
                                 "/bin/cat", str(root / "README.md")], capture_output=True)
        assert result.returncode != 0, "Live repository must remain unreadable"
        # Its own folder works. What other apps keep in the shared temporary folders, and other apps, are out of reach.
        def attempt(*command):
            return subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), *command], capture_output=True).returncode == 0
        assert attempt("/usr/bin/touch", str(directory / "own")) and attempt("/bin/cat", str(directory / "own"))
        assert attempt("/bin/cat", str(project / "file.txt")), "The project's copy must be readable"
        assert not attempt("/usr/bin/touch", str(project / "file.txt")), "The project's copy must not be writable"
        for shared in ("/private/tmp", str(directory.parent)):
            with tempfile.NamedTemporaryFile(dir=shared, prefix="ai-reviewer-decoy-") as other:
                assert not attempt("/bin/cat", other.name), f"A file in {shared} must not be readable"
                assert not attempt("/usr/bin/touch", other.name + "-new"), f"{shared} must not be writable"
        for command in (("/usr/bin/open", "-g", str(directory)), ("/bin/ls", str(Path.home() / "Library")),
                        ("/usr/bin/security", "find-generic-password", "-s", "com.ai-reviewer")):
            assert not attempt(*command), command
        # A search that finds too much is cut short, and the next call still works.
        def call(number, pattern):
            return json.dumps({"jsonrpc": "2.0", "id": number, "method": "tools/call",
                               "params": {"name": "search_files", "arguments": {"pattern": pattern}}}) + "\n"
        tools = subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), binary, "project-tools", str(project)],
                               input=call(1, "same line") + call(2, "from the"), capture_output=True, text=True, timeout=20)
        broad, narrow = [json.loads(line)["result"]["content"][0]["text"] for line in tools.stdout.splitlines()]
        assert broad.startswith("large.txt:1:") and "There is more" in broad[-200:], broad[-200:]
        assert narrow == "file.txt:1:from the commit", narrow
        # What a run started it can stop, and nothing else.
        assert attempt("/bin/sh", "-c", "sleep 30 & kill $!"), "A run must be able to stop what it started"
        with subprocess.Popen(["/bin/sleep", "30"]) as other:
            assert not attempt("/bin/kill", str(other.pid)), "Other processes must be out of reach"
            other.kill()
    finally:
        shutil.rmtree(project)
        for name in created:
            subprocess.run([str(helper), "delete", name], check=True)

print("Sandbox checks passed (preferences IPC read, denied IPC write, unrelated IPC, live repository, shared temporary folders, keychain, other apps, broad search, signals).")
