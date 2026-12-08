import Cocoa
import Speech
import AVFoundation

/// Push-to-talk with Claude from the Touch Bar.
/// Hold the mascot: it listens (your words show up live). Let go: what you said goes to
/// Claude Code (`claude -p`), and the reply is shown on the bar and read out loud.
/// Follow-up questions continue the same conversation for a while.
final class VoiceChat: NSObject {
    enum Phase { case off, listening, thinking, replying, error }

    private(set) var phase: Phase = .off
    private(set) var phaseStart = CACurrentMediaTime()
    private(set) var heard = ""
    private var message = ""            // error / note text
    private var noteTitle = "Voice"
    private var noteMood: Mood = .waiting
    private var pages: [String] = []
    private var pageTimes: [Double] = []  // when each page starts, relative to phaseStart

    /// Folder the conversation runs in (the project of the Claude session you're working in).
    var cwdProvider: (() -> String?)?

    /// What to do with your words: false = type them into your Claude session (default), true = ask Claude here.
    var askClaude: Bool {
        get { UserDefaults.standard.object(forKey: "voiceAsksClaude") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "voiceAsksClaude") }
    }
    /// Paste mode: called with the transcript; returns the note to show (title, text).
    var onDictation: ((String) -> (String, String))?

    var speakReplies: Bool {
        get { UserDefaults.standard.object(forKey: "speakReplies") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "speakReplies") }
    }

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var finishWork: DispatchWorkItem?
    private var process: Process?
    private let synth = AVSpeechSynthesizer()
    // Diagnostics for "Didn't catch that": did audio arrive, how loud, and what did the recognizer say.
    private let levelLock = NSLock()
    private var buffers = 0
    private var peak: Float = 0
    private var lastError = ""
    /// The touch got cancelled mid-hold: keep listening and stop on a pause (or a tap).
    private var handsFree = false
    private var lastHeardAt = 0.0

    // The ongoing conversation (resumed for follow-ups until it goes quiet or the folder changes).
    private var conversation: (id: String, cwd: String, at: Date)?
    private static let conversationTimeout: TimeInterval = 15 * 60

    private static let systemPrompt = """
        The user is talking to you by voice from a Touch Bar strip on their MacBook. \
        Their words come from speech recognition, so expect small transcription mistakes. \
        Your reply is shown as one line of small text on the Touch Bar and read aloud: \
        answer in at most two or three short sentences of plain spoken English. \
        No markdown, no lists, no code blocks, no emoji.
        """

    var isActive: Bool { phase != .off }

    func newConversation() { conversation = nil }

    // MARK: Hold / release

    func pressBegan() {
        cancelAll()
        let speech = SFSpeechRecognizer.authorizationStatus()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if speech == .notDetermined || mic == .notDetermined {
            show(error: "Allow the microphone and speech recognition, then hold again")
            requestPermissions()
            return
        }
        guard speech == .authorized, mic == .authorized else {
            show(error: "Turn on Microphone + Speech Recognition for Touchbar Claude in System Settings")
            return
        }
        startListening()
    }

    func pressEnded() {
        guard phase == .listening else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        request?.endAudio()
        // Give the recognizer a moment to deliver the final transcript.
        let work = DispatchWorkItem { [weak self] in self?.finishListening() }
        finishWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    /// The system cancelled the touch (we never saw the finger lift): carry on hands-free.
    func pressCancelled() {
        guard phase == .listening, engine != nil else { return }
        handsFree = true
        lastHeardAt = CACurrentMediaTime()
    }

    /// Tap: while listening, send now; otherwise dismiss whatever is showing.
    func tap() {
        if phase == .listening, engine != nil { pressEnded() } else { dismiss() }
    }

    /// Tap while a reply is up: dismiss it (and stop talking).
    func dismiss() {
        cancelAll()
        setPhase(.off)
    }

    private func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { _ in
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.phase == .error else { return }
                    if ok && SFSpeechRecognizer.authorizationStatus() == .authorized {
                        self.show(error: "All set. Hold the mascot and talk")
                    }
                }
            }
        }
    }

    // MARK: Listening

    private func startListening() {
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            show(error: "Speech recognition isn't available right now")
            return
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            show(error: "No microphone found")
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        buffers = 0; peak = 0; lastError = ""
        NSLog("[voice] mic format: %@ on-device:%d", format.description, recognizer.supportsOnDeviceRecognition ? 1 : 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            req.append(buf)
            guard let self, let ch = buf.floatChannelData else { return }
            var m: Float = 0
            for i in 0..<Int(buf.frameLength) { m = max(m, abs(ch[0][i])) }
            self.levelLock.lock(); self.buffers += 1; self.peak = max(self.peak, m); self.levelLock.unlock()
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            show(error: "Couldn't start the microphone")
            return
        }
        self.engine = engine
        self.request = req
        handsFree = false
        lastHeardAt = CACurrentMediaTime()
        heard = ""
        setPhase(.listening)
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.request === req else { return }
                if let error {
                    self.lastError = (error as NSError).localizedDescription + " [\((error as NSError).domain) \((error as NSError).code)]"
                    NSLog("[voice] recognizer error: %@", self.lastError)
                }
                if let result {
                    let now = result.bestTranscription.formattedString
                    if now != self.heard { self.lastHeardAt = CACurrentMediaTime() }
                    self.heard = now
                    if result.isFinal, self.phase == .listening, self.engine == nil { self.finishListening() }
                } else if error != nil, self.phase == .listening, self.engine == nil {
                    self.finishListening()
                }
            }
        }
    }

    private func finishListening() {
        guard phase == .listening else { return }
        finishWork?.cancel(); finishWork = nil
        task?.cancel(); task = nil
        request = nil
        let text = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        levelLock.lock(); let n = buffers, pk = peak; levelLock.unlock()
        NSLog("[voice] heard=\"%@\" buffers=%d peak=%.4f error=%@", text, n, pk, lastError)
        if text.isEmpty {
            show(error: n == 0 ? "No sound from the microphone" : "Didn't catch that. Hold and talk")
            return
        }
        if !askClaude, let paste = onDictation {
            let (title, note) = paste(text)
            show(note: note, title: title, mood: .idle)
            return
        }
        ask(text)
    }

    // MARK: Asking Claude

    private func ask(_ text: String) {
        setPhase(.thinking)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var cwd = cwdProvider?() ?? home
        if !FileManager.default.fileExists(atPath: cwd) { cwd = home }

        var args = ["-p", text, "--output-format", "json", "--append-system-prompt", Self.systemPrompt]
        if let c = conversation, c.cwd == cwd, Date().timeIntervalSince(c.at) < Self.conversationTimeout {
            args += ["--resume", c.id]
        }

        let p = Process()
        if let bin = Self.claudePath() {
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = args
        } else {   // not in a usual place: let a login shell find it
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "exec claude \"$@\"", "claude"] + args
        }
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = (extra + (env["PATH"]?.split(separator: ":").map(String.init) ?? [])).joined(separator: ":")
        env["CLAUDEBAR_VOICE"] = "1"   // our hook ignores this session, so it doesn't take over the bar
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice

        p.terminationHandler = { [weak self] proc in
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.process = nil
                self.handle(output: data, stderr: errText, status: proc.terminationStatus, cwd: cwd)
            }
        }
        do { try p.run() } catch {
            show(error: "Couldn't start Claude Code (is `claude` installed?)")
            return
        }
        process = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self, weak p] in
            guard let self, let p, self.process === p, p.isRunning else { return }
            self.process = nil
            p.terminate()
            self.show(error: "Claude took too long. Try again")
        }
    }

    private func handle(output: Data, stderr: String, status: Int32, cwd: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            let line = stderr.split(separator: "\n").last.map(String.init) ?? "Claude Code failed (exit \(status))"
            show(error: line)
            return
        }
        if let sid = obj["session_id"] as? String { conversation = (sid, cwd, Date()) }
        let result = (obj["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if (obj["is_error"] as? Bool) == true || result.isEmpty {
            show(error: result.isEmpty ? "Claude didn't answer" : result)
            return
        }
        showReply(result)
    }

    private static func claudePath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: Showing the reply

    private func showReply(_ text: String) {
        let plain = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        pages = Self.paginate(plain, width: 370)
        pageTimes = []
        var t = 0.0
        for page in pages {
            pageTimes.append(t)
            t += max(2.5, Double(page.count) * 0.075)
        }
        pageTimes.append(t + 3)   // linger on the last page, then go away
        setPhase(.replying)
        if speakReplies {
            let u = AVSpeechUtterance(string: plain)
            u.rate = AVSpeechUtteranceDefaultSpeechRate
            synth.speak(u)
        }
    }

    /// Splits text into chunks that each fit on one line of the bar.
    private static func paginate(_ text: String, width: CGFloat) -> [String] {
        let font = NSFont.systemFont(ofSize: 12)
        func w(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        var pages: [String] = [], line = ""
        for word in text.split(separator: " ").map(String.init) {
            let candidate = line.isEmpty ? word : line + " " + word
            if w(candidate) > width, !line.isEmpty { pages.append(line); line = word } else { line = candidate }
        }
        if !line.isEmpty { pages.append(line) }
        return pages.isEmpty ? [""] : pages
    }

    func show(note: String, title: String, mood: Mood) {
        noteTitle = title; noteMood = mood
        message = note
        pageTimes = [0, max(2.5, Double(note.count) * 0.06)]
        setPhase(.error)
    }

    private func show(error: String) {
        noteTitle = "Voice"; noteMood = .waiting
        message = error
        pageTimes = [0, max(4, Double(error.count) * 0.08)]
        setPhase(.error)
    }

    private func setPhase(_ p: Phase) {
        phase = p
        phaseStart = CACurrentMediaTime()
    }

    private func cancelAll() {
        finishWork?.cancel(); finishWork = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop(); engine = nil
        task?.cancel(); task = nil
        request = nil
        if let p = process { process = nil; p.terminate() }
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }

    // MARK: Scene for the bar

    /// What the bar should show, or nil when voice isn't active.
    func scene(spinner: (Double) -> String) -> Scene? {
        let t = CACurrentMediaTime() - phaseStart
        switch phase {
        case .off:
            return nil
        case .listening:
            if handsFree, engine != nil {
                let quiet = CACurrentMediaTime() - lastHeardAt
                if (!heard.isEmpty && quiet > 1.8) || quiet > 8 { pressEnded() }
            }
            let said = heard.isEmpty ? "Go ahead, I'm listening" : Self.tail(heard, max: 60)
            return Scene(mood: .idle, t: t, title: "Listening…", subtitle: said)
        case .thinking:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            return Scene(mood: .working, t: t, title: spinner(t) + dots, subtitle: "“\(heard)”")
        case .replying:
            if t > (pageTimes.last ?? 0) && !synth.isSpeaking { setPhase(.off); return nil }
            let i = max(0, (pageTimes.dropLast().lastIndex { $0 <= t }) ?? 0)
            return Scene(mood: .idle, t: t, title: "Claude", subtitle: pages[min(i, pages.count - 1)])
        case .error:
            if t > (pageTimes.last ?? 4) { setPhase(.off); return nil }
            return Scene(mood: noteMood, t: t, title: noteTitle, subtitle: message)
        }
    }

    private static func tail(_ s: String, max n: Int) -> String {
        s.count <= n ? s : "…" + s.suffix(n)
    }
}
