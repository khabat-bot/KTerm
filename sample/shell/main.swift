import Foundation
import Darwin

// CI test for KTerm built-in commands, pipes, and redirects.
// Compile with: swiftc app/KTerm/Shell.swift sample/shell/main.swift -o shell-test

func fail(_ message: String) -> Never {
    let text = "shell test failed: " + message + "\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(1)
}

func check(_ condition: Bool, _ message: String) {
    if !condition {
        fail(message)
    }
}

let fm = FileManager.default
let docs = fm.temporaryDirectory.appendingPathComponent("kterm-shell-test-\(UUID().uuidString)")
try! fm.createDirectory(at: docs, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: docs) }

let shell = Shell(documentsURL: docs)

func run(_ line: String) -> String {
    do {
        let tokens = try Shell.tokenize(line)
        return shell.runLine(tokens: tokens)
    } catch let error as ShellError {
        return error.message + "\n"
    } catch {
        return "tokenize error\n"
    }
}

// Make test files through the shell itself.
check(run("echo alpha > lines.txt") == "", "echo redirect should be silent")
check(run("echo \"Beta one\" >> lines.txt") == "", "echo append should be silent")
check(run("echo beta two >> lines.txt") == "", "echo append should be silent")
check(run("echo gamma >> lines.txt") == "", "echo append should be silent")
check(run("cat lines.txt") == "alpha\nBeta one\nbeta two\ngamma\n", "cat file")

// Grep options and file input.
check(run("grep beta lines.txt") == "beta two\n", "grep fixed text from file")
check(run("grep -i beta lines.txt") == "Beta one\nbeta two\n", "grep -i")
check(run("grep -n -i beta lines.txt") == "2:Beta one\n3:beta two\n", "grep -n -i")
check(run("grep -v alpha lines.txt") == "Beta one\nbeta two\ngamma\n", "grep -v")
check(run("grep 'a.c' lines.txt") == "", "grep must be fixed text, not regex")
check(run("cat lines.txt | grep -i beta") == "Beta one\nbeta two\n", "grep reads pipe input")

// Pipes and redirects.
check(run("cat lines.txt | grep -i beta | wc -l") == "2\n", "pipe chain")
check(run("cat lines.txt | wc -w") == "6\n", "wc -w from pipe")
check(run("wc -c lines.txt") == "30\n", "wc -c from file")
check(run("wc -l lines.txt") == "4\n", "wc -l")
check(run("echo hello > out.txt") == "", "redirect create")
check(run("echo world >> out.txt") == "", "redirect append")
check(run("cat out.txt") == "hello\nworld\n", "redirect content")
check(run("cat out.txt | head -n 1") == "hello\n", "head from pipe")
check(run("tail -n 1 out.txt") == "world\n", "tail from file")
check(run("cat lines.txt | head -n 2") == "alpha\nBeta one\n", "head -n")
check(run("cat lines.txt | tail -n 2") == "beta two\ngamma\n", "tail -n")
check(run("cat lines.txt | grep beta > beta.txt") == "", "pipe with redirect")
check(run("cat beta.txt | wc -l") == "1\n", "grep fixed case in redirect")
check(run("cat missing.txt").contains("file not found"), "missing file error")
check(run("ls | cat | wc -l") == "3\n", "three stage pipe with ls")

// Find and other inspection commands.
let found = run("find . -name \"*.txt\" | grep out")
check(found == "out.txt\n", "find and grep pipe: got \(found.debugDescription)")
check(run("du -h .").contains("\t.\n"), "du -h")
check(run("df").contains("Documents"), "df")
check(!run("date").isEmpty, "date")
check(run("uname -a").contains("Darwin"), "uname -a")
check(!run("whoami").isEmpty, "whoami")
check(run("env").contains("="), "env")
check(run("which ls").contains("built-in"), "which built-in")
check(run("which nope").contains("not found"), "which unknown")
check(run("history").contains("which nope"), "history")

// Program lookup rules: bare names use Documents/bin, ./name uses the current folder.
try! fm.createDirectory(at: docs.appendingPathComponent("bin"), withIntermediateDirectories: true)
check(run("echo prog > bin/fastfetch") == "", "create bin program")
check(shell.executableURL(forCommand: "fastfetch")?.path == docs.appendingPathComponent("bin/fastfetch").standardizedFileURL.path, "bare name finds Documents/bin")
check(shell.executableURL(forCommand: "missing") == nil, "bare name missing")
check(run("echo hi > hello") == "", "create current folder program")
check(shell.executableURL(forCommand: "./hello")?.path == docs.appendingPathComponent("hello").standardizedFileURL.path, "dot slash finds current folder")
check(shell.executableURL(forCommand: "./missing") == nil, "dot slash missing")
check(run("which fastfetch").contains("bin/fastfetch"), "which finds Documents/bin program")
check(shell.isBuiltinCommand("ls"), "builtin check")
check(!shell.isBuiltinCommand("fastfetch"), "program is not a builtin")
try! fm.createDirectory(at: docs.appendingPathComponent("sub"), withIntermediateDirectories: true)
check(run("cd sub") == "", "cd sub")
check(shell.executableURL(forCommand: "./hello") == nil, "dot slash is relative to current folder")
check(run("cd ..") == "", "cd parent")

// IPA lookup rules: bare name or name.ipa uses Documents/Apps, ./name.ipa uses the current folder.
try! fm.createDirectory(at: docs.appendingPathComponent("Apps"), withIntermediateDirectories: true)
check(run("echo ipa > Apps/game.ipa") == "", "create Documents/Apps/game.ipa")
let appsGame = docs.appendingPathComponent("Apps/game.ipa").standardizedFileURL.path
check(shell.ipaURL(forCommand: "game.ipa")?.path == appsGame, "bare game.ipa finds Documents/Apps")
check(shell.ipaURL(forCommand: "game")?.path == appsGame, "bare game finds Documents/Apps")
check(shell.ipaURL(forCommand: "missing") == nil, "bare missing IPA")
check(shell.ipaURL(forCommand: "missing.ipa") == nil, "bare missing .ipa")
check(shell.ipaURL(forCommand: "./game.ipa") == nil, "dot slash IPA uses current folder")
check(run("echo ipa > local.ipa") == "", "create current folder local.ipa")
check(shell.ipaURL(forCommand: "./local.ipa")?.path == docs.appendingPathComponent("local.ipa").standardizedFileURL.path, "dot slash finds current folder IPA")
check(shell.ipaURL(forCommand: "./Apps/game.ipa")?.path == appsGame, "dot slash path finds IPA")

// Installed programs in Documents/bin shadow built-ins with the same name.
let installedPwd = docs.appendingPathComponent("bin/pwd")
try! Data("#!/bin/sh\n".utf8).write(to: installedPwd)
try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installedPwd.path)
check(shell.isBuiltinCommand("pwd"), "pwd is a built-in")
check(shell.executableURL(forCommand: "pwd")?.path == installedPwd.standardizedFileURL.path, "installed pwd found for priority over built-in")

// App commands must not run in a pipe.
let appInPipe = Shell.pipelineCommands(try! Shell.tokenize("ls | cc foo.c"))
check(appInPipe == ["ls", "cc"], "pipeline command extraction")
check(run("ls | cc foo.c").contains("pipes work only between KTerm built-ins"), "reject app command in pipe")
check(run("cc foo.c | wc -l").contains("Pipes work only between KTerm built-ins"), "reject app command at start of pipe")
check(run("ls | nope").contains("Unknown command"), "unknown command in pipe")

print("shell tests passed")
