// SecondsOption.swift
// AfterTalkCLI
//
// Turns the seconds that someone gives in an option into times the code can use.

/// The largest number of seconds an option can mean, about 30 years. A value such as `inf` is this one.
/// Converting larger numbers to `Duration` or a whole number would end the program.
private let longestTime: Double = 1_000_000_000

extension Duration {
    /// The time that an option of `seconds` stands for, `minimum` seconds or longer. Not a number counts as `minimum`.
    static func option(seconds: Double, atLeast minimum: Double = 0) -> Duration {
        .milliseconds(wholeMilliseconds(seconds: seconds, atLeast: minimum))
    }
}

/// The same as ``Duration/option(seconds:atLeast:)``, in milliseconds.
func wholeMilliseconds(seconds: Double, atLeast minimum: Double = 0) -> Int {
    guard seconds > minimum else { return Int((minimum * 1000).rounded()) }
    return Int((min(seconds, longestTime) * 1000).rounded())
}
