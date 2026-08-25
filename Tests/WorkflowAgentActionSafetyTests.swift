//
//  WorkflowAgentActionSafetyTests.swift
//  notch — pure-logic tests
//
//  The two predicates WorkflowAgentActuator's frontmost-app gates are built on.
//  These used to be ad-hoc `case` checks inside `perform`, and the second gate's
//  allowlist held exactly ONE case (`runShell`) — so `runAppleScript` was refused
//  whenever Perch happened to be the frontmost app. That is the moment the user
//  has just typed into the notch, and it silently broke every headless lane that
//  routes through the in-app AppleScript path: calendar writes, music, and the
//  headless `applescript` tool.
//
//  Modelling both gates as properties on the action makes the rule explicit and
//  the switches exhaustive, so a new action case cannot be added without deciding
//  which side of each gate it falls on.
//

import Foundation

enum WorkflowAgentActionSafetyTests {

    /// Every action case, so the suite is exhaustive by construction.
    private static let allActions: [(action: WorkflowAgentAction, label: String)] = [
        (.clickElement(ref: "@e1", role: nil, label: nil), "clickElement"),
        (.clickAt(xPixels: 10, yPixels: 20), "clickAt"),
        (.typeText("hello"), "typeText"),
        (.pasteText("hello"), "pasteText"),
        (.pressKey(key: "c", modifiers: [.command]), "pressKey"),
        (.scroll(xPixels: 1, yPixels: 2, scrollDown: true, lineCount: 3), "scroll"),
        (.runAppleScript(source: "tell application \"Calendar\" to count calendars"), "runAppleScript"),
        (.runShell(command: "echo hi"), "runShell"),
        (.done(summary: "done"), "done"),
        (.fail(reason: "stuck"), "fail"),
    ]

    static func run() -> Bool {
        var runner = TestRunner()

        // --- Gate 1: keep synthetic KEYBOARD input on the task's target app. ----
        // Clicks and scrolls are position-targeted and do not depend on keyboard
        // focus, so they must NOT be held behind a focus check.
        let keyboardInputCases: Set<String> = ["typeText", "pasteText", "pressKey"]
        for (action, label) in allActions {
            runner.expect(
                action.synthesizesKeyboardInput,
                keyboardInputCases.contains(label),
                "synthesizesKeyboardInput(\(label))"
            )
        }

        // --- Gate 2: never act on the user's UI while Perch itself is frontmost. -
        // The rule is "does this action reach the user's screen at all", NOT an
        // allowlist. AppleScript and shell drive apps through their own scripting
        // interfaces and never touch focus, the pointer, or the keyboard.
        let userInterfaceCases: Set<String> = [
            "clickElement", "clickAt", "typeText", "pasteText", "pressKey", "scroll",
        ]
        for (action, label) in allActions {
            runner.expect(
                action.touchesUserInterface,
                userInterfaceCases.contains(label),
                "touchesUserInterface(\(label))"
            )
        }

        // --- The regression this suite exists for. ------------------------------
        // A headless AppleScript must survive Perch being frontmost. This is the
        // exact call the calendar tool makes via run_trusted_applescript_in_app.
        runner.expectFalse(
            WorkflowAgentAction
                .runAppleScript(source: "tell application \"Calendar\" to count calendars")
                .touchesUserInterface,
            "a headless AppleScript is not a UI action (calendar/music/applescript lanes)"
        )
        runner.expectFalse(
            WorkflowAgentAction.runShell(command: "echo hi").touchesUserInterface,
            "a shell command is not a UI action"
        )

        // A terminal action actuates nothing, so neither gate may ever refuse it.
        for (action, label) in allActions where action.isTerminal {
            runner.expectFalse(action.touchesUserInterface, "terminal \(label) touches no UI")
            runner.expectFalse(
                action.synthesizesKeyboardInput, "terminal \(label) synthesizes no input"
            )
        }

        return runner.report(suite: "WorkflowAgentActionSafety")
    }
}
