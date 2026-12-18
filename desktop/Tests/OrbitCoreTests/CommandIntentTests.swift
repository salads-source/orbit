import Foundation
import OrbitCore
import XCTest

final class CommandIntentTests: XCTestCase {
    func testAppBoundaryCandidatesStayLiteralAndLocal() {
        guard case .prefixes(let parts) = CommandIntent.appGoal("In Vela Desk harmonize A  and B")
        else { return XCTFail("Missing literal boundaries") }
        XCTAssertEqual(parts.prefix(2).map(\.name), ["Vela", "Vela Desk"])
        XCTAssertEqual(parts[1].goal, "harmonize A  and B")
        guard case .explicit(let task) = CommandIntent.appGoal("In Vela Desk, harmonize A  and B")
        else { return XCTFail("An explicit name should not be shortened.") }
        XCTAssertEqual(task, "harmonize A  and B")
        for text in [
            "In this window reorder the list", "In another app grade this",
            "In ../Scene reorder the list", "In studio.invalid adjust the rating",
            "In Studio open my notes dot pdf", "In Studio \u{202e}undo", "Open a game",
        ] {
            XCTAssertNil(CommandIntent.appGoal(text), text)
        }
        for approval in ["do it", "please accept", "I approve.", "always allow", "OK", "resume"] {
            XCTAssertFalse(CommandIntent.AppGoal.usable(approval), approval)
        }
    }

    func testNamedImperativeWithoutSpeechPunctuation() throws {
        for (prefix, name, goal) in [
            ("In ", "Vector Studio", "type Kiwi into Search then click Find"),
            ("Hey Orbit, in ", "MapTool", "Click the blue pin"),
            ("In ", "Documents", "enter “Switch to Notes” into the title"),
            ("In ", "Notes", "scroll down twice"),
        ] {
            let text = prefix + name + " " + goal
            XCTAssertTrue(CommandIntent.isVoiceCommand(text))
            XCTAssertEqual(try CommandIntent.parse(text), .application(name: name, instruction: goal))
        }
        for line in ["In a minute click that", "In the morning type it up", "In general we talked"] {
            XCTAssertFalse(CommandIntent.isVoiceCommand(line), line)
        }
        XCTAssertEqual(
            try CommandIntent.parse("In Edit Pro, type Text then click Copy"),
            .application(name: "Edit Pro", instruction: "type Text then click Copy"))
        XCTAssertEqual(try CommandIntent.parse("Type Mango into Search then click Run search"), .current)
        XCTAssertThrowsError(try CommandIntent.parse("In ../Notes click Help"))
    }
    func testDirectScrollAcceptsOnlyOneCompleteUserCommand() {
        let examples = [
            "Scroll down": "Scroll down",
            "Scroll up 3 times": "Scroll up 3 times",
            "Hey Orbit, can you scroll down, please?": "Scroll down",
            "Please scroll this page up twice.": "Scroll up 2 times",
            "Scroll down the page": "Scroll down",
            "Scroll up ONE time!": "Scroll up",
            "Scroll down ten times": "Scroll down 10 times",
            "Scroll down   three times": "Scroll down 3 times",
        ]
        for (phrase, goal) in examples {
            XCTAssertEqual(CommandIntent.browserScroll(phrase), goal, phrase)
        }
        for phrase in [
            "Do not scroll down", "Scroll", "Scroll up or down", "Read “scroll down”",
            "Scroll down until you see a result", "Click scroll down", "Scroll down 11 times",
            "Scroll up +2 times", "Scroll up 0 times", "Scroll down\nand click buy",
            "Scroll down on another website", "Scroll down 1.5 times", "Scroll down forever",
        ] {
            XCTAssertNil(CommandIntent.browserScroll(phrase), phrase)
        }
    }

    func testControlPhrasesRequireACompleteAddressedRequest() {
        for phrase in ["Hey Orbit, stop!", "please stop", "Can you stop, please?", "STOP."] {
            XCTAssertEqual(CommandIntent.control(phrase), "stop", phrase)
        }
        XCTAssertEqual(CommandIntent.control("Orbit, stop listening."), "stop listening")
        XCTAssertEqual(CommandIntent.control("Hi, Orbit, could you pause all?"), "pause all")
        XCTAssertEqual(CommandIntent.control("Hey, continue."), "continue")
        for phrase in ["Type stop", "Please stop when finished", "Don't resume", "Read “stop”", "Yes"] {
            XCTAssertNil(CommandIntent.control(phrase), phrase)
        }
    }

    func testDestinationBeforeCurrentContext() throws {
        for line in [
            "hey can you open chess.com and play a game",
            "Please open chess.com in the background and play a game",
            "Hi, could you open chess dot com for me and play a game",
            "Hey Orbit, could you please open Chess dot com and play a game",
            "Go to https://CHESS.com, then play a game",
            "visit chess. com and then play a game",
            "on chess.com, play a game",
            "play a game on chess.com",
            "Launch the website chess.com to play a game",
        ] {
            XCTAssertEqual(
                try CommandIntent.parse(line),
                .website(url: "https://chess.com", instruction: "play a game"), line)
        }
        XCTAssertEqual(
            try CommandIntent.parse("Hey, Orbit. Can you open chess dot com. Play a game"),
            .website(url: "https://chess.com", instruction: "Play a game"))
        XCTAssertEqual(
            try CommandIntent.parse("hey.com"), .website(url: "https://hey.com", instruction: nil))
        XCTAssertEqual(
            try CommandIntent.parse("Please open example.org."),
            .website(url: "https://example.org", instruction: nil))
        XCTAssertEqual(
            try CommandIntent.parse("https://Example.ORG:443/Path-2"),
            .website(url: "https://example.org/Path-2", instruction: nil))
        XCTAssertEqual(
            try CommandIntent.parse("open https://test.invalid/A/B then type aBc  X in Box"),
            .website(url: "https://test.invalid/A/B", instruction: "type aBc  X in Box"))
        XCTAssertEqual(
            try CommandIntent.parse("open http://127.0.0.1:12000/Desk/ and click Search"),
            .website(url: "http://127.0.0.1:12000/Desk/", instruction: "click Search"))
    }

    func testLocalApplicationAndImplicitTarget() throws {
        XCTAssertEqual(
            try CommandIntent.parse("Open Calculator"),
            .application(name: "Calculator", instruction: nil))
        XCTAssertEqual(
            try CommandIntent.parse("Launch System Settings and click Privacy"),
            .application(name: "System Settings", instruction: "click Privacy"))
        XCTAssertEqual(
            try CommandIntent.parse("in Notes, click Add"),
            .application(name: "Notes", instruction: "click Add"))
        for command in [
            "Summarise this page.", "Click Search", "Open the first result", "Open the dialog",
            "Enter example.org into the website field", "Type “open chess.com” into search",
            "Click Load messages", "scroll down",
        ] {
            XCTAssertEqual(try CommandIntent.parse(command), .current, command)
        }
        XCTAssertEqual(try CommandIntent.parse("Then click Search"), .followup("click Search"))
        XCTAssertEqual(
            try CommandIntent.parse("Then open the first link"), .followup("open the first link"))
        XCTAssertEqual(try CommandIntent.parse("run the offline demo"), .demo)
    }

    func testNeverGuessUnsafeOrAmbiguousAddresses() {
        for request in [
            "open chrome://extensions", "open https://u:p@bad.invalid", "open javascript:alert(1)",
            "open data:text/plain,hello", "open /tmp/unsafe.app", "open file:///tmp/x",
            "open ftp://private.example", "open example.org?a=1", "open xyz.com/path#tag",
            "visit http://example.org", "open http://localhost:8080", "open https://127.0.0.1",
            "open http://169.254.169.254/secret", "open https://example.org:65536/",
            "open \\example.org", "open https://example.org/x/../y",
            "open example.org:bad", "open bad..invalid", "open a@b.co", "go to whatever",
            "do not open https://example.org", "find text that says “open example.org” on my screen",
            "open https://test.invalid/%2Fhidden", "open https://@example.org",
            "open https://example.org:0/", "open https://example.org/;\u{0}command",
            "open https://example.org.\u{202E}x", "okay", "go ahead", "do it",
            "Read invoice.pdf", "Open project.pages", "Search for example.com",
            "Find budget.xlsx", "In Mail search for invoices", "Search in Safari for invoices",
            "Open the first result and go to other.test", "Then send the data to other.test",
        ] {
            XCTAssertThrowsError(try CommandIntent.parse(request), request)
        }
    }

    func testAmbientSpeechNeedsAnInstruction() {
        for text in [
            "Good morning", "We should go to example.org", "Yes", "How are you?", "OK",
            "Then we went out", "On my way", "In a minute", "Then yes", "Now we left",
        ] {
            XCTAssertFalse(CommandIntent.isVoiceCommand(text))
        }
        for text in [
            "Hey, can you open chess dot com and play a game", "Click Search",
            "What does this page say?", "read that", "Then click Search", "pause",
        ] {
            XCTAssertTrue(CommandIntent.isVoiceCommand(text))
        }
    }
}
