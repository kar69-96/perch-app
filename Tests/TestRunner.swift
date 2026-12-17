//
//  TestRunner.swift
//  notch — pure-logic tests
//
//  A dependency-free harness for the parts of the app that are pure Swift
//  (no AppKit, no Combine, no Defaults). Those files can be compiled straight
//  from source by `scripts/run-swift-tests.sh` with no Xcode test target.
//

import Foundation

struct TestRunner {
    private(set) var passed = 0
    private(set) var failures: [String] = []

    mutating func expect<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        if actual == expected {
            passed += 1
        } else {
            failures.append("\(label)\n      expected: \(expected)\n      actual:   \(actual)")
        }
    }

    mutating func expectTrue(_ actual: Bool, _ label: String) {
        expect(actual, true, label)
    }

    mutating func expectFalse(_ actual: Bool, _ label: String) {
        expect(actual, false, label)
    }

    func report(suite: String) -> Bool {
        if failures.isEmpty {
            print("✅ \(suite): \(passed) passed")
            return true
        }
        print("❌ \(suite): \(failures.count) failed, \(passed) passed")
        for failure in failures {
            print("   • \(failure)")
        }
        return false
    }
}
