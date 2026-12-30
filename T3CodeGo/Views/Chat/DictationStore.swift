import AgentAppCore
import Combine
import Foundation
import T3ClientCore

/// 每次录音使用独立的识别器，授权弹窗关闭后也要重新核对目标草稿。
@MainActor
final class DictationStore: ObservableObject {
    @Published private(set) var waiting = false
    @Published private(set) var recording = false
    @Published var error: String?
    private var manager: SpeechInputManager?
    private var observers = Set<AnyCancellable>()
    private var generation = UUID()

    func start(store: ComposerStore, in scope: DeliveryScope) {
        guard !recording, !waiting, scope == store.scope, store.restored else { return }
        let token = UUID()
        generation = token
        let speech = SpeechInputManager()
        manager = speech
        error = nil
        waiting = true
        observers.removeAll()
        speech.$isRecording.dropFirst().sink { [weak self, weak speech] value in
            Task { @MainActor in
                guard let self, self.generation == token else {
                    if value { speech?.stopRecording() }
                    return
                }
                self.waiting = false
                self.recording = value
                if !value { self.generation = UUID() }
            }
        }.store(in: &observers)
        speech.$errorMessage.compactMap { $0 }.sink { [weak self] message in
            guard let self, self.generation == token else { return }
            self.error = message
            self.waiting = false
        }.store(in: &observers)
        var previous = store.draft.text
        speech.toggleRecording(currentText: previous) { [weak self, weak store, weak speech] text in
            guard let self, self.generation == token, let store, store.scope == scope,
                  store.draft.text == previous, speech?.isRecording == true else { return }
            store.edit(text, in: scope)
            previous = text
        }
    }

    func stop() {
        generation = UUID()
        if manager?.isRecording == true { manager?.stopRecording() }
        manager = nil
        recording = false
        waiting = false
    }
}
