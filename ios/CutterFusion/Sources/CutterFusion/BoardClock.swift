//
//  BoardClock.swift
//  CutterFusion
//
//  Maps the cutter board's clock (microseconds since power-up, in each IM line) onto the phone's
//  clock (systemUptime, the same clock as ARFrame.timestamp).
//
//  Bluetooth delivers in bursts, so a sample's arrival time is "reading time + a delay that varies".
//  The smallest (arrival − board time) over the last couple of seconds is the clock offset plus the
//  link's shortest delay. On top of that, `latency` (measured by MountCalibration.estimateLatency)
//  covers the link's shortest delay and the chip's own fusion delay.
//

import Foundation

public struct BoardClock {
    /// Seconds subtracted after the offset: shortest link delay + the chip's fusion delay.
    public var latency: Double
    /// How far back the minimum is taken (seconds).
    public var window: Double

    private var history: [(arrival: Double, offset: Double)] = []   // increasing offsets (monotonic deque)
    private var lastBoard: Double?
    /// Board time of the newest sample (seconds).
    public private(set) var newestBoardTime: Double?
    /// Samples missing, judged from gaps in the board's times.
    public private(set) var dropped = 0
    public private(set) var received = 0

    public init(latency: Double = 0.02, window: Double = 2) {
        self.latency = latency
        self.window = window
    }

    public mutating func reset() {
        history.removeAll()
        lastBoard = nil
        newestBoardTime = nil
    }

    /// Phone time of a sample read at `boardMicros`, which arrived at `arrival` (phone seconds).
    /// The second value is the mapping without `latency` (used to measure the latency).
    public mutating func map(boardMicros: Int64, arrival: Double) -> (time: Double, unshifted: Double) {
        let board = Double(boardMicros) / 1e6
        if let last = lastBoard {
            if board < last - 0.5 {
                reset()   // the board restarted
            } else if board - last > 0.025 {
                dropped += Int(((board - last) / 0.01).rounded()) - 1
            }
        }
        lastBoard = board
        newestBoardTime = board
        received += 1
        let offset = arrival - board
        while let back = history.last, back.offset >= offset { history.removeLast() }
        history.append((arrival, offset))
        while let front = history.first, front.arrival < arrival - window, history.count > 1 {
            history.removeFirst()
        }
        let unshifted = board + (history.first?.offset ?? offset)
        return (unshifted - latency, unshifted)
    }

    /// Current offset estimate (phone − board, seconds), for the HUD.
    public var offset: Double? { history.first?.offset }
}
