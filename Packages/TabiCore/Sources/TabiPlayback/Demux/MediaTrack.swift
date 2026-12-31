import Foundation

/// One selectable stream inside a programme.
public struct MediaTrack: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable { case video, audio, subtitle }

    /// What a dual mono broadcast track plays: the main sound, the second
    /// one (usually the original language or audio description), or both.
    public enum DualMono: String, Sendable, Hashable, CaseIterable { case main, sub, both }

    public var id: Int
    public var kind: Kind
    /// ISO 639 code as the stream gives it.
    public var language: String?
    public var title: String?
    public var codec: String
    public var channels = 0
    public var isDualMono = false
    public var isARIBCaption = false
    public var isDefault = false
}
