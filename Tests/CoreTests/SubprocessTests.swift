import Foundation
import Testing

@testable import Core

struct SubprocessTests {
  @Test func drainsBothOutputStreamsWhileSendingInput() throws {
    let input = Data(String(repeating: "fixture\n", count: 50_000).utf8)
    let result = try Subprocess.run(
      executable: "/usr/bin/awk",
      arguments: [#"{ print; print > "/dev/stderr" }"#],
      input: input)

    #expect(result.status == 0)
    #expect(result.stdout == input)
    #expect(result.stderr == input)
  }

  @Test func childCanExitWithoutReadingInput() throws {
    let result = try Subprocess.run(
      executable: "/usr/bin/false", arguments: [], input: Data(repeating: 0, count: 400_000))

    #expect(result.status == 1)
    #expect(result.stdout.isEmpty)
    #expect(result.stderr.isEmpty)
  }

  @Test(arguments: ["stdout", "stderr"]) func stopsWhenEitherOutputStreamExceedsTheLimit(stream: String) {
    let program = stream == "stdout"
      ? #"BEGIN { for (i = 0; i < 5000; i++) print "fixture" }"#
      : #"BEGIN { for (i = 0; i < 5000; i++) print "fixture" > "/dev/stderr" }"#
    #expect(throws: Subprocess.CaptureError.self) {
      try Subprocess.run(executable: "/usr/bin/awk", arguments: [program], input: nil, outputLimit: 1_024)
    }
  }
}
