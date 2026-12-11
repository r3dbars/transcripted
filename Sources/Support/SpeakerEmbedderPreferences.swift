// SpeakerEmbedderPreferences.swift
// Speaker-embedding ("voiceprint") model choices for meeting diarization.

import Foundation

enum SpeakerEmbedderChoice: String, CaseIterable, Identifiable {
    case weSpeaker = "wespeaker"
    case eRes2Net = "eres2net"
    case reDimNet2 = "redimnet2"

    var id: String { rawValue }
}
