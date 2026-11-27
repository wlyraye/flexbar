import os

/// Unified structured logging for FlexBar (`com.aououou.FlexBar`).
///
/// Inspect live logs with:
/// `/usr/bin/log show --last 5m --info --predicate 'subsystem == "com.aououou.FlexBar"'`
public enum Log {
    public static let subsystem = "com.aououou.FlexBar"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let bar = Logger(subsystem: subsystem, category: "bar")
    public static let scanner = Logger(subsystem: subsystem, category: "scanner")
    public static let drag = Logger(subsystem: subsystem, category: "drag")
    public static let snapshot = Logger(subsystem: subsystem, category: "snapshot")
    public static let memory = Logger(subsystem: subsystem, category: "memory")
}
