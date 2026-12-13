// HubEmbedding.swift
//
// So entra quando este projeto e compilado como modulo do app unificado
// AIStatus (`-D EMBEDDED`). O app avulso (./build.sh) nem compila este arquivo.
//
// O AIStatus mostra UM item na menu bar para Claude, Gemini e Codex. Para
// escolher qual fonte manda no item ele precisa de um resumo pequeno de cada
// uma, e da imagem da barra que a propria fonte desenha -- assim cada uma
// continua aparecendo exatamente como no app avulso.

#if EMBEDDED
import AppKit
import Combine
import Foundation

public struct HubSnapshot {
    /// Alguma sessao visivel esperando voce (aprovacao, pergunta).
    public let waiting: Bool
    /// Alguma sessao visivel trabalhando agora.
    public let working: Bool
    /// Atualizacao mais recente entre as sessoes visiveis.
    public let lastActivity: Date?
    /// % usado da janela de 5h que a barra descreve; nil se desconhecido ou virado.
    public let fiveHourPct: Double?
    /// O dado de uso esta velho.
    public let stale: Bool
}

extension Store {
    public var hubSnapshot: HubSnapshot {
        let five = usage.fiveHour
        return HubSnapshot(
            waiting: headline == .waiting,
            working: headline == .working,
            lastActivity: visibleSessions.map(\.updatedAt).max(),
            fiveHourPct: (five?.rolledOver == false) ? five?.pct : nil,
            stale: usage.isStale
        )
    }

    /// A mesma imagem que o app avulso poe na menu bar.
    public func hubBarImage() -> NSImage {
        MenuIcon.image(state: headline, lines: menuLines, phase: pulse.phase)
    }

    /// Dispara em qualquer mudanca que altere o resumo ou a imagem, inclusive
    /// cada quadro da animacao do icone.
    public var hubChanges: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }
            .merge(with: pulse.objectWillChange.map { _ in () })
            .eraseToAnyPublisher()
    }
}
#endif
