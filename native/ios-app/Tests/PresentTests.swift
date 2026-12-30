import XCTest
import BledropShare
@testable import Sidepass

/// Port of the Android `PresentTest`.
final class PresentTests: XCTestCase {
    private let studio = Pc(name: "Studio-PC", key: FakePcs.studio)
    private let studio2 = Pc(name: "Studio-PC-2", key: FakePcs.studio2)
    private let macbook = Pc(name: "Mika's MacBook Air", key: FakePcs.macbook)
    private let link = SharePreview.link(host: "transit.example.org", url: "https://transit.example.org/planner")
    private let photos = SharePreview.files(names: ["a.jpg", "b.jpg"], bytes: 2048)

    private let words = BundleWords(language: "en")!

    private func present(_ state: ShareUiState, _ preview: SharePreview, reader: Bool = false) -> Screen {
        presentSheet(words, state, card: ShareCard(preview: preview), reader: reader)
    }

    private func shown(_ state: ShareUiState) -> Screen { present(state, link) }

    private var pickerRows: [PcRow] {
        [
            PcRow(pc: studio, mark: .lastUsed, bars: 3),
            PcRow(pc: studio2, mark: nil, bars: 3),
            PcRow(pc: macbook, mark: nil, bars: 1),
        ]
    }

    private var picker: ShareUiState { .pick(rows: pickerRows, chosen: FakePcs.studio2, stillLooking: false) }

    private var differentKeyRows: [PcRow] {
        [PcRow(pc: Pc(name: "Studio-PC", key: FakePcs.studioReinstalled), mark: .differentKey, bars: 3)]
    }

    private var differentKey: ShareUiState { .pick(rows: differentKeyRows, chosen: nil, stillLooking: false) }

    private var everyState: [ShareUiState] {
        [
            .looking,
            .countdown(pc: studio, window: 1, restarts: 0),
            picker,
            differentKey,
            .pick(rows: pickerRows, chosen: nil, stillLooking: true),
            .sending(studio),
            .code(studio, again: false),
            .code(studio, again: true),
            .sent(studio),
            .noPcNearby,
            .failed(.couldNotSend(studio)),
            .failed(.couldNotSend(nil)),
            .failed(.keyChanged(chosen: studio, now: FakePcs.studioReinstalled)),
            .failed(.needsUpdate(studio)),
            .failed(.pairFirst(studio)),
            .failed(.pairingOff(studio)),
        ] + allRadioProblems.map { .blocked($0) } + allTextProblems.map { .failed(.unsendable($0)) }
    }

    private var everyFileState: [ShareUiState] {
        [.offered(studio), .failed(.notFetched(studio))] + allFileProblems.map { .failed(.cannotOffer($0)) }
    }

    private func spelledOut(_ s: String) -> String { s.map(String.init).joined(separator: " ") }

    func testEveryPickerRowShowsIts8HexKeyAndTheLastPcSaysSoBesideIt() {
        XCTAssertEqual(
            ["\(FakePcs.studio.fingerprint) · last used", FakePcs.studio2.fingerprint, FakePcs.macbook.fingerprint],
            shown(picker).rows.map(\.keyLine)
        )
    }

    func testThePickerHasNoTitleMarksTheChosenRowAndNamesTheChosenPcOnItsButton() {
        let screen = shown(picker)
        XCTAssertNil(screen.title)
        XCTAssertEqual([false, true, false], screen.rows.map(\.chosen))
        XCTAssertEqual([nil, nil, nil], screen.rows.map(\.warning))
        XCTAssertEqual(Screen.Button(label: "Send to Studio-PC-2", tap: .send), screen.primary)
    }

    func testARowWithTheLastPcsNameAndAnotherKeyWarnsThatTheKeyIsDifferent() {
        let screen = shown(differentKey)
        XCTAssertEqual(1, screen.rows.count)
        XCTAssertEqual("Different key than last time", screen.rows.first?.warning)
        XCTAssertEqual(FakePcs.studioReinstalled.fingerprint, screen.rows.first?.keyLine)
        XCTAssertEqual(Screen.Button(label: "Choose a device", tap: .send, enabled: false), screen.primary)
    }

    func testTheNoteAboutCheckingKeysShowsOnlyWhenAKeyIsWhatTellsTheRowsApart() {
        let note = "Two names alike? Check the key each device shows."
        let twin = PcRow(pc: Pc(name: "Studio-PC", key: FakePcs.den), mark: nil, bars: 3)

        XCTAssertNil(shown(picker).rowsNote)
        XCTAssertNil(shown(.pick(rows: Array(pickerRows.prefix(1)), chosen: FakePcs.studio2, stillLooking: false)).rowsNote)
        XCTAssertEqual(note, shown(.pick(rows: pickerRows + [twin], chosen: FakePcs.studio2, stillLooking: false)).rowsNote)
        XCTAssertEqual(note, shown(differentKey).rowsNote)
    }

    func testAScreenReaderHearsEachRowAsNameKeyLetterByLetterSignalAndBadge() {
        let spelled = spelledOut(FakePcs.studio.fingerprint)
        XCTAssertEqual(
            [
                "Studio-PC, Key \(spelled), strong signal, last used",
                "Studio-PC-2, Key \(spelledOut(FakePcs.studio2.fingerprint)), strong signal",
                "Mika's MacBook Air, Key \(spelledOut(FakePcs.macbook.fingerprint)), weak signal",
            ],
            shown(picker).rows.map(\.spoken)
        )
        let fair = differentKeyRows.map { PcRow(pc: $0.pc, mark: $0.mark, bars: 2) }
        XCTAssertEqual(
            ["Studio-PC, Key \(spelledOut(FakePcs.studioReinstalled.fingerprint)), fair signal, Different key than last time"],
            shown(.pick(rows: fair, chosen: nil, stillLooking: false)).rows.map(\.spoken)
        )
        XCTAssertEqual("Key \(spelled)", shown(.sent(studio)).keyLine?.spoken)
    }

    func testThePickerCannotSendWhileNoRowIsChosen() {
        XCTAssertEqual(false, shown(.pick(rows: pickerRows, chosen: nil, stillLooking: false)).primary?.enabled)
    }

    func testThePickerSaysWhenMorePcsMayStillAppear() {
        XCTAssertNil(shown(picker).moreComing)
        XCTAssertEqual(
            "Looking for more devices…",
            shown(.pick(rows: pickerRows, chosen: FakePcs.studio2, stillLooking: true)).moreComing
        )
    }

    func testTheCountdownNamesThePcAndItsKeyAndOffersChangePcAndSendNow() {
        let screen = shown(.countdown(pc: studio, window: 1, restarts: 0))
        XCTAssertEqual("Sending to Studio-PC", screen.title)
        XCTAssertEqual("Key \(FakePcs.studio.fingerprint)", screen.keyLine?.shown)
        XCTAssertEqual([.changePc, .send], screen.taps)
    }

    func testTheCountdownIsARingThatClosesOverTheWindowAndItsSecondsAreSpokenAndNotWritten() {
        let one = shown(.countdown(pc: studio, window: 1, restarts: 0))
        XCTAssertEqual(
            Screen.Link.countdown(Screen.Face(initial: "S", hue: hue(FakePcs.studio.fingerprint)), window: 1, restarts: 0),
            one.link
        )
        XCTAssertNil(one.body)
        XCTAssertEqual("Sending to Studio-PC. Sends in 1 second", one.spoken)
        XCTAssertEqual("Sending to Studio-PC. Sends in 5 seconds", shown(.countdown(pc: studio, window: 5, restarts: 0)).spoken)
    }

    func testEveryStateDrawsTheLinkThatFitsItAndNoneWhereNoPcIsNamed() {
        let face = Screen.Face(initial: "S", hue: hue(FakePcs.studio.fingerprint))
        XCTAssertEqual(.looking, shown(.looking).link)
        XCTAssertEqual(.sending(face), shown(.sending(studio)).link)
        XCTAssertEqual(.waiting(face), shown(.offered(studio)).link)
        XCTAssertEqual(.sent(face), shown(.sent(studio)).link)
        let named: [ShareUiState.Why] = [
            .notFetched(studio),
            .couldNotSend(studio),
            .keyChanged(chosen: studio, now: FakePcs.studioReinstalled),
            .needsUpdate(studio),
            .pairFirst(studio),
            .pairingOff(studio),
        ]
        for why in named { XCTAssertEqual(.failed(initial: "S"), shown(.failed(why)).link, "\(why)") }

        let unnamed: [ShareUiState] = [picker, differentKey, .noPcNearby, .failed(.couldNotSend(nil))]
            + allRadioProblems.map { .blocked($0) }
            + allTextProblems.map { .failed(.unsendable($0)) }
            + allFileProblems.map { .failed(.cannotOffer($0)) }
        for state in unnamed { XCTAssertNil(shown(state).link, "\(state)") }
    }

    func testAPcsColourComesFromItsKeySoTheSameKeyIsTheSameColourInARowAndInTheLink() {
        XCTAssertEqual(229, hue("68f53e51"))
        XCTAssertEqual(16, hue("23385f21"))
        XCTAssertEqual(0, hue("00000000"))
        XCTAssertEqual(15, hue("ffff0000"))

        let row = shown(picker).rows.first!
        XCTAssertEqual(Screen.Face(initial: "S", hue: hue(FakePcs.studio.fingerprint)), row.face)
        guard case .sending(let linkFace) = shown(.sending(studio)).link else {
            return XCTFail("Sending draws no sending link")
        }
        XCTAssertEqual(row.face, linkFace)
        XCTAssertEqual("M", shown(picker).rows.last?.face.initial)
    }

    func testAFaceTakesTheFirstLetterOfTheNameWholeAndInCapitalsAndNoneFromNoName() {
        XCTAssertEqual("A", face(Pc(name: "akyl", key: FakePcs.studio)).initial)
        XCTAssertEqual("\u{00C9}", face(Pc(name: " \u{00E9}lan", key: FakePcs.studio)).initial)
        XCTAssertEqual("😀", face(Pc(name: "😀 desk", key: FakePcs.studio)).initial)
        XCTAssertEqual("", face(Pc(name: "", key: FakePcs.studio)).initial)
    }

    func testThePickerHasNoTitleOnScreenAndIsNamedForAScreenReader() {
        XCTAssertEqual("Choose a device", shown(picker).spoken)
        XCTAssertNil(shown(.sending(studio)).spoken)
    }

    func testSentClosesOnAnyTapAndHasNoButtonUnlessAScreenReaderIsOnWhichGetsDone() {
        let sent = shown(.sent(studio))
        XCTAssertTrue(sent.tapCloses)
        XCTAssertEqual([], sent.taps)

        let read = present(.sent(studio), link, reader: true)
        XCTAssertFalse(read.tapCloses)
        XCTAssertEqual(Screen.Button(label: "Done", tap: .close), read.primary)

        for state in (everyState + everyFileState).filter({ $0 != .sent(studio) }) {
            XCTAssertFalse(shown(state).tapCloses, "\(state)")
        }
    }

    func testSentIsFeltAsDoneAndEveryFailureAsRefusedAndNothingElseIsFelt() {
        for state in everyState + everyFileState {
            let expected: Haptic?
            switch state {
            case .sent: expected = .confirm
            case .failed: expected = .reject
            default: expected = nil
            }
            XCTAssertEqual(expected, shown(state).haptic, "\(state)")
        }
    }

    func testTheSentScreenSaysThePcAsksBeforeItKeepsAnything() {
        let screen = shown(.sent(studio))
        XCTAssertEqual("Sent to Studio-PC", screen.title)
        XCTAssertEqual("Key \(FakePcs.studio.fingerprint)", screen.keyLine?.shown)
        XCTAssertEqual("Studio-PC asks before it keeps anything.", screen.body)
    }

    func testNoScreenClaimsWhatThePhoneCannotObserve() {
        for state in everyState {
            let words = shown(state).words.lowercased()
            for claim in ["delivered", "opened", "received", "accepted"] {
                XCTAssertFalse(words.contains(claim), "\(state) says \(claim)")
            }
        }
    }

    func testEveryScreenNamesAPcOnlyTogetherWithItsKey() {
        for state in everyState {
            let screen = shown(state)
            if (screen.title ?? "").contains("Studio-PC") {
                XCTAssertTrue(screen.words.contains(FakePcs.studio.fingerprint), "\(state)")
            }
        }
    }

    func testAChangedKeyShowsBothKeysAndSaysNothingWasSent() {
        let screen = shown(.failed(.keyChanged(chosen: studio, now: FakePcs.studioReinstalled)))
        XCTAssertEqual("Studio-PC has a new key", screen.title)
        XCTAssertEqual(
            [
                Screen.Fact(label: "Expected", value: FakePcs.studio.fingerprint),
                Screen.Fact(label: "Now", value: FakePcs.studioReinstalled.fingerprint),
            ],
            screen.facts
        )
        XCTAssertTrue(screen.body?.contains("Nothing was sent") == true)
    }

    /// iOS wording: Bluetooth off opens Settings ("Open Settings"), where Android turns it on ("Turn on").
    func testEachRadioProblemSaysWhatToTurnOnOrAllow() {
        func blocked(_ problem: RadioProblem) -> Screen { shown(.blocked(problem)) }
        XCTAssertEqual("Bluetooth is off", blocked(.bluetoothOff).title)
        XCTAssertEqual("Open Settings", blocked(.bluetoothOff).primary?.label)
        XCTAssertEqual("Permission needed", blocked(.permissionMissing).title)
        XCTAssertEqual("Allow", blocked(.permissionMissing).primary?.label)
        XCTAssertEqual(
            "Allow Sidepass to use Bluetooth so it can reach devices nearby.",
            blocked(.permissionMissing).body
        )
        XCTAssertEqual("Location is off", blocked(.locationOff).title)
        XCTAssertEqual("Open Settings", blocked(.locationOff).primary?.label)
        XCTAssertTrue(blocked(.locationOff).body?.contains("Sidepass does not read your location") == true)
    }

    /// iOS wording: the body names iOS and Settings › Bluetooth, where Android names Permissions › Nearby devices.
    func testAPermissionTheSystemWillNotAskForAgainSendsTheUserToSettingsAndSaysWhereToAllowIt() {
        let screen = shown(.blocked(.permissionRefused))
        XCTAssertEqual("Permission needed", screen.title)
        XCTAssertEqual(Screen.Button(label: "Open Settings", tap: .fix), screen.primary)
        XCTAssertEqual(
            "iOS will not ask again. Open Settings and turn on Bluetooth for Sidepass.",
            screen.body
        )
    }

    func testStatesThatCanBeRetriedOfferItAndUnsendableTextOffersOnlyClose() {
        XCTAssertEqual([.close, .retry], shown(.noPcNearby).taps)
        XCTAssertEqual([.close, .retry], shown(.failed(.couldNotSend(studio))).taps)
        for problem in allRadioProblems {
            XCTAssertEqual([.close, .fix], shown(.blocked(problem)).taps, "\(problem)")
        }
        for problem in allTextProblems {
            XCTAssertEqual([.close], shown(.failed(.unsendable(problem))).taps, "\(problem)")
        }
    }

    func testASecretThatNeedsPairingAsksForTheCodeThePcShows() {
        let screen = present(.code(studio, again: false), .secret(chars: 8))
        XCTAssertEqual("Type the code Studio-PC shows", screen.title)
        XCTAssertEqual(
            "Studio-PC takes secrets only from devices paired with it. Pair now, and the secret goes with the pairing.",
            screen.body
        )
        XCTAssertEqual("000 000", screen.code?.placeholder)
        XCTAssertEqual(Screen.Button(label: "Pair and send", tap: .enterCode), screen.primary)
        XCTAssertEqual(Screen.Button(label: "Cancel", tap: .close), screen.secondary)
        XCTAssertFalse(canEdit(.code(studio, again: false), preview: .secret(chars: 8)))
        XCTAssertEqual("Code not recognized. Type the 6 digits again.", present(.code(studio, again: true), .secret(chars: 8)).body)
    }

    func testEveryScreenHasAButtonButSendingAndSentThatATapCloses() {
        for state in (everyState + everyFileState).filter({ $0 != .sending(studio) }) {
            let screen = shown(state)
            XCTAssertTrue(!screen.taps.isEmpty || screen.tapCloses, "\(state)")
        }
    }

    func testTextCanBeEditedUntilItIsOnTheAirAndFilesNever() {
        let text = SharePreview.text("see you at 8")
        XCTAssertTrue(canEdit(.looking, preview: text))
        XCTAssertTrue(canEdit(.countdown(pc: studio, window: 1, restarts: 0), preview: .secret(chars: 12)))
        XCTAssertTrue(canEdit(.noPcNearby, preview: text))
        XCTAssertFalse(canEdit(.sending(studio), preview: text))
        XCTAssertFalse(canEdit(.sent(studio), preview: text))
        XCTAssertFalse(canEdit(.looking, preview: .files(names: ["a.pdf"], bytes: 10)))
    }

    func testTheHeaderShowsWhatIsBeingShared() {
        XCTAssertEqual(
            Screen.Header(kind: .link, title: "transit.example.org", detail: "https://transit.example.org/planner"),
            shown(.looking).header
        )
        XCTAssertEqual(
            Screen.Header(kind: .text, title: "Text", detail: "see you at 8"),
            present(.looking, .text("see you at 8")).header
        )
        XCTAssertNil(present(.failed(.unsendable(.empty)), .text("")).header)
    }

    func testASecretIsNamedByItsLengthAndNeverShown() {
        XCTAssertEqual(
            Screen.Header(kind: .secret, title: "Secret", detail: "12 characters, hidden"),
            present(.looking, .secret(chars: 12)).header
        )
        XCTAssertEqual("1 character, hidden", present(.looking, .secret(chars: 1)).header?.detail)
        XCTAssertNil(present(.failed(.unsendable(.empty)), .secret(chars: 0)).header)
    }

    func testASecretThatCannotBeSentIsCalledASecretAndOtherTextIsCalledText() {
        for problem in allTextProblems {
            var secretScreen = present(.failed(.unsendable(problem)), .secret(chars: 5))
            secretScreen.header = nil
            var textScreen = shown(.failed(.unsendable(problem)))
            textScreen.header = nil
            let forSecret = secretScreen.words
            let forText = textScreen.words

            XCTAssertTrue(forSecret.contains("secret") && !forSecret.contains("text"), "\(problem): \(forSecret)")
            XCTAssertTrue(forText.contains("text") && !forText.contains("secret"), "\(problem): \(forText)")
        }
    }

    func testASentSecretSaysThePcAsksFirstAndClaimsNoMoreThanThat() {
        let screen = present(.sent(studio), .secret(chars: 12))
        XCTAssertEqual("Sent to Studio-PC", screen.title)
        XCTAssertEqual("Studio-PC asks before it keeps anything.", screen.body)
    }

    func testAPcThatNeedsUpdatingOrPairingFirstIsNamedAndOnlyCloseIsOffered() {
        let update = present(.failed(.needsUpdate(studio)), .link(host: "example.org", url: "https://example.org"))
        XCTAssertEqual("Can't send to Studio-PC", update.title)
        XCTAssertEqual("Key \(FakePcs.studio.fingerprint)", update.keyLine?.shown)
        XCTAssertEqual("It needs a newer Sidepass to receive from this phone. Nothing was sent.", update.body)
        XCTAssertEqual([.close], update.taps)

        let pair = present(.failed(.pairFirst(studio)), .link(host: "example.org", url: "https://example.org"))
        XCTAssertEqual("Can't send to Studio-PC", pair.title)
        XCTAssertEqual("It takes shares only from paired devices now. Pair with it in Sidepass first.", pair.body)
        XCTAssertEqual([.close], pair.taps)
    }

    func testASecretWherePairingIsOffCanBeTriedAgainOncePairingIsOn() {
        let screen = present(.failed(.pairingOff(studio)), .secret(chars: 12))
        XCTAssertEqual("Can't send to Studio-PC", screen.title)
        XCTAssertEqual("It isn't taking pairings now. Turn on pairing there, then try again.", screen.body)
        XCTAssertEqual(Screen.Button(label: "Try again", tap: .retry), screen.primary)
        XCTAssertEqual(Screen.Button(label: "Close", tap: .close), screen.secondary)
    }

    func testSharedFilesAreNamedInTheHeaderWithTheirSize() {
        XCTAssertEqual(
            Screen.Header(kind: .files, title: "2 files, 2.0 KB", detail: "a.jpg, b.jpg"),
            present(.looking, photos).header
        )
        XCTAssertEqual(
            Screen.Header(kind: .files, title: "a.jpg", detail: "1 file, 1.0 KB"),
            present(.looking, .files(names: ["a.jpg"], bytes: 1024)).header
        )
    }

    func testFilesAreSaidToBePreparedOnlyWhileASealedCopyIsMade() {
        let preparing = ShareUiState.sending(studio, preparing: true)
        XCTAssertEqual("Preparing files. Keep this open until Studio-PC is asked.", present(preparing, photos).body)
        XCTAssertNil(present(.sending(studio), photos).body)
        XCTAssertNil(present(preparing, .text("hi")).body)
    }

    func testOfferedFilesSayWhereToAcceptAndThatTheSheetMayClose() {
        let screen = present(.offered(Pc(name: "Studio-PC", key: FakePcs.studio)), photos)
        XCTAssertEqual("Accept on Studio-PC", screen.title)
        XCTAssertEqual(.close, screen.secondary?.tap)
        XCTAssertNil(screen.primary)
    }

    func testSentForFilesClaimsTheFetchAndForTextOnlyThatThePcAsksFirst() {
        let pc = Pc(name: "Studio-PC", key: FakePcs.studio)
        XCTAssertEqual("Studio-PC has fetched them.", present(.sent(pc), photos).body)
        XCTAssertEqual("Studio-PC asks before it keeps anything.", present(.sent(pc), .text("hi")).body)
    }

    func testOnlyAMissingNetworkOffersTryAgainAmongFilesThatCannotBeOffered() {
        let retryable = allFileProblems.filter {
            present(.failed(.cannotOffer($0)), photos).primary?.tap == .retry
        }
        XCTAssertEqual([.noWifi], retryable)
    }

    func testNamesAreRepairedToWhatAReceiverAcceptsAndNeverRepeat() {
        XCTAssertEqual(
            ["image.jpg", "image (2).jpg", "__evil.sh", "file", "a_b", "notes", "notes (2)"],
            sendableNames(["image.jpg", "image.jpg", "../evil.sh", nil, "a/b", "notes", "notes"])
        )
        let repaired = sendableNames(["x\u{202E}gpj.exe", "IMAGE.JPG", "image.jpg"])
        XCTAssertEqual(3, Set(repaired).count, "\(repaired)")
        XCTAssertTrue(repaired.allSatisfy { reducedName($0) != nil }, "\(repaired)")
        // A lone dot, once trimmed, names no file.
        XCTAssertEqual(["file", "file (2)"], sendableNames([". ", " ."]))
    }

    func testNoFilesAndNamesThatOverflowOneOfferAreRefusedBeforeAnyIsReadAndSizeNeverIs() {
        XCTAssertEqual(.empty, sendProblem([]))
        XCTAssertNil(sendProblem((0..<50).map { "IMG_20261215_\($0).jpg" }))
        XCTAssertEqual(.tooMany, sendProblem((0..<400).map { "IMG_20261215_\($0).jpg" }))
    }

    func testTheSendNotificationWaitsForAcceptThenCountsBytes() {
        XCTAssertEqual(
            SendNote(title: "Preparing a.mp4", text: "1.00 GB of 5.00 GB", permille: 200),
            sendNote(words, .one("a.mp4"), pc: nil, sent: nil, total: 5 << 30, preparing: 1 << 30)
        )
        XCTAssertEqual(
            SendNote(title: "Preparing a.mp4", text: "12 B", permille: nil),
            sendNote(words, .one("a.mp4"), pc: nil, sent: nil, total: 0, preparing: 12)
        )
        XCTAssertEqual(
            SendNote(title: "Sending a.mp4", text: "Asking the other device", permille: nil),
            sendNote(words, .one("a.mp4"), pc: nil, sent: nil, total: 0)
        )
        XCTAssertEqual(
            SendNote(title: "Sending a.mp4 to Studio-PC", text: "Waiting for Studio-PC to accept", permille: nil),
            sendNote(words, .one("a.mp4"), pc: "Studio-PC", sent: nil, total: 5 << 30)
        )
        XCTAssertEqual(
            SendNote(title: "Sending a.mp4 to Studio-PC", text: "1.20 GB of 5.00 GB", permille: 239),
            sendNote(words, .one("a.mp4"), pc: "Studio-PC", sent: 1_288_490_188, total: 5 << 30)
        )
    }

    func testSeveralFilesAreCountedInTheSendNotificationAndOneIsNamed() {
        XCTAssertEqual(.one("a.mp4"), outbound(["a.mp4"]))
        XCTAssertEqual(.many(3), outbound(["a.jpg", "b.jpg", "c.jpg"]))
        XCTAssertEqual("Preparing 3 files", sendNote(words, .many(3), pc: nil, sent: nil, total: 0, preparing: 12).title)
        XCTAssertEqual("Sending 3 files", sendNote(words, .many(3), pc: nil, sent: nil, total: 0).title)
        XCTAssertEqual("Sending 3 files to Studio-PC", sendNote(words, .many(3), pc: "Studio-PC", sent: nil, total: 0).title)
        XCTAssertEqual("Sent 3 files to Studio-PC", words.about(.many(3), "sent_file_to", "sent_files_to", "Studio-PC"))
        XCTAssertEqual("Studio-PC did not take a.mp4", words.about(.one("a.mp4"), "pc_refused_file", "pc_refused_files", "Studio-PC"))
        XCTAssertEqual("Studio-PC did not take 1 file", words.about(.many(1), "pc_refused_file", "pc_refused_files", "Studio-PC"))
    }

    func testAPcThatSentNoNameIsCalledUnnamed() {
        XCTAssertEqual("Sent to Unnamed device", shown(.sent(Pc(name: pcName(""), key: FakePcs.studio))).title)
    }

    func testTextThatFlipsCarriesALockThatSaysWhichWayItGoes() {
        let plain = presentSheet(words, .looking, card: ShareCard(preview: .text("Tr0ub4dor&3"), flips: true)).header
        let secret = presentSheet(words, .looking, card: ShareCard(preview: .secret(chars: 11), flips: true)).header
        let url = presentSheet(words, .looking, card: ShareCard(preview: link, flips: true)).header

        XCTAssertEqual(Screen.Lock(on: false, spoken: "Send as secret, off"), plain?.lock)
        XCTAssertEqual(Screen.Lock(on: false, spoken: "Send as secret, off"), url?.lock)
        XCTAssertEqual(
            Screen.Header(
                kind: .secret,
                title: "Secret",
                detail: "11 characters, hidden",
                lock: Screen.Lock(on: true, spoken: "Send as secret, on")
            ),
            secret
        )
    }

    func testAShareThatCannotChangeHasNoLock() {
        let files = SharePreview.files(names: ["a.jpg"], bytes: 1024)
        for preview in [link, .text("see you at 8"), .secret(chars: 12), files] {
            XCTAssertNil(presentSheet(words, .sending(studio), card: ShareCard(preview: preview)).header?.lock, "\(preview)")
        }
    }

    func testACountdownThatStartedOverIsDrawnFromTheStart() {
        var first = present(.countdown(pc: studio, window: 1, restarts: 0), link)
        var again = present(.countdown(pc: studio, window: 1, restarts: 1), link)

        XCTAssertNotEqual(first.link, again.link)
        first.link = nil
        again.link = nil
        XCTAssertEqual(first, again)
    }

    /// "\r\n" is one Character of two control scalars; receivers refuse either.
    func testSendableNamesRepairAControlInsideOneCharacter() {
        XCTAssertEqual(sendableNames(["a\r\nb.txt", "c\u{7F}\u{301}.txt"]), ["a__b.txt", "c_\u{301}.txt"])
    }


    /// Cut as Android's `take(120)` counts, in UTF-16 units, and never inside a surrogate pair.
    func testSendableNamesAreCutAt120Utf16Units() {
        let emoji = String(repeating: "😀", count: 70) // 140 units
        let cut = sendableNames([emoji])[0]
        XCTAssertEqual(cut.utf16.count, 120)
        XCTAssertEqual(utf16Prefix("a😀", 2), "a")
    }

    /// Sizes read the way the phone's region writes numbers, as Android's format does.
    func testSizesFollowTheRegion() {
        XCTAssertEqual(bytes(3_400_000, locale: Locale(identifier: "de_DE")), "3,2 MB")
        XCTAssertEqual(bytes(3_400_000, locale: Locale(identifier: "en_US")), "3.2 MB")
    }


    /// The button names the iPhone's own Settings app, whose name differs from Android's word in
    /// French ("Réglages") and Brazilian Portuguese ("Ajustes").
    func testSettingsIsNamedAsOnTheIphone() {
        let expected = ["en": "Open Settings", "fr": "Ouvrir Réglages", "pt-BR": "Abrir Ajustes", "es": "Abrir Ajustes", "de": "Einstellungen öffnen"]
        for (language, label) in expected {
            let words = BundleWords(language: language)!
            let screen = presentSheet(words, .blocked(.bluetoothOff), card: ShareCard(preview: link), reader: false)
            XCTAssertEqual(label, screen.primary?.label, language)
        }
        let refused = presentSheet(BundleWords(language: "fr")!, .blocked(.permissionRefused), card: ShareCard(preview: link), reader: false)
        XCTAssertTrue(refused.body?.contains("Réglages") == true, refused.body ?? "")
    }


    /// As Android's textShared: the lock as the user left it wins over any guess.
    func testTextUnlockedBeforeAnEditStaysText() {
        let password = "Tr0ub4dor&3"
        guard case .secret = ShareRequest(text: password).shared() else { return XCTFail("a password is guessed a secret") }
        guard case .text = ShareRequest(text: password, sensitive: true, unlocked: true).shared() else {
            return XCTFail("unlocked text came back locked")
        }
        guard case .secret = ShareRequest(text: "hello there", secret: true).shared() else { return XCTFail("kept locked") }
    }

    /// Files that could not be read are refused as such, not taken for an empty text share.
    func testSharedFilesNoneCouldReadAreUnreadable() {
        guard case .files(let files) = ShareRequest(text: nil, unreadable: true).shared() else {
            return XCTFail("taken for text")
        }
        XCTAssertEqual(.unreadable, files.problem)
    }

}

extension Screen {
    /// Every word on the screen and every word a screen reader hears, one per line.
    var words: String {
        var parts: [String?] = [
            header?.title, header?.detail, title, spoken, keyLine?.shown, keyLine?.spoken,
            body, moreComing, rowsNote, footnote,
        ]
        parts += [primary?.label, secondary?.label]
        parts += facts.flatMap { [$0.label, $0.value] }
        parts += rows.flatMap { [$0.name, $0.keyLine, $0.warning, $0.spoken] }
        return parts.compactMap { $0 }.joined(separator: "\n")
    }

    var taps: [Tap] { [secondary, primary].compactMap { $0?.tap } }
}
