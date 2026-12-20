import Foundation
import UserNotifications
import AVFoundation
import MediaPlayer
import UIKit

enum Scheduler {
    static let key = "alarms"

    static func store(_ list: [[String: Any]]) {
        UserDefaults.standard.set(list, forKey: key)
    }

    static func stored() -> [[String: Any]] {
        return UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
    }

    static func reschedule() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        let list = stored()
        let cal = Calendar.current
        let now = Date()
        var items: [(Date, [String: Any])] = []

        for a in list {
            guard let on = a["on"] as? Bool, on, let t = a["time"] as? String else { continue }
            let parts = t.split(separator: ":").compactMap { Int($0) }
            if parts.count != 2 { continue }
            let days = a["days"] as? [Int] ?? []
            for k in 0..<8 {
                guard let day = cal.date(byAdding: .day, value: k, to: now),
                      let d = cal.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: day),
                      d > now else { continue }
                let wd = cal.component(.weekday, from: d) - 1
                let ymd = cal.dateComponents([.year, .month, .day], from: d)
                let dkey = String(format: "%04d%02d%02d", ymd.year ?? 0, ymd.month ?? 0, ymd.day ?? 0)
                if (a["skip"] as? String) == dkey { continue }
                if days.isEmpty || days.contains(wd) {
                    items.append((d, a))
                    if days.isEmpty { break }
                }
            }
        }
        items.sort { $0.0 < $1.0 }

        var budget = 60
        for (d, a) in items {
            let id = a["id"] as? String ?? "x"
            let isBed = (a["bed"] as? Bool) ?? false
            var label = a["label"] as? String ?? ""
            if label.isEmpty { label = "Time to wake up!" }
            let offset: Double = 0
            for n in 0..<(isBed ? 1 : 8) {
                if budget <= 0 { return }
                budget -= 1
                let fire = d.addingTimeInterval(offset + Double(n) * 30)
                let content = UNMutableNotificationContent()
                content.title = isBed ? "Bedtime" : (n == 0 ? "Wake up!" : "Still asleep?")
                content.body = isBed ? label : label + " Tap to turn off."
                content.sound = isBed ? UNNotificationSound.default : UNNotificationSound(named: UNNotificationSoundName("alarm.wav"))
                content.userInfo = ["alarmId": id]
                let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fire)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let req = UNNotificationRequest(identifier: "\(id)-\(Int(d.timeIntervalSince1970))-\(n)", content: content, trigger: trigger)
                center.add(req, withCompletionHandler: nil)
            }
        }
    }

    static func dismiss(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { reqs in
            var ids: [String] = []
            for r in reqs where (r.content.userInfo["alarmId"] as? String) == id {
                if let t = r.trigger as? UNCalendarNotificationTrigger,
                   let next = t.nextTriggerDate(),
                   next.timeIntervalSinceNow < 600 {
                    ids.append(r.identifier)
                }
            }
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
        center.removeAllDeliveredNotifications()
    }
}

final class AlarmEngine: NSObject {
    static let shared = AlarmEngine()

    var player: AVAudioPlayer?
    var ringingId: String?
    var startedAt = Date()
    var fade = false
    var speak = false
    var label = "Time to wake up"
    var lastSpoke = Date()
    var fired = Set<String>()
    var precancel = Set<String>()
    var snoozeAt: [String: Date] = [:]
    var cache: [String: Data] = [:]
    let synth = AVSpeechSynthesizer()
    var timer: Timer?

    func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        swapPlayer(pat: nil)
        player?.volume = 0
        player?.play()
        let t = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc func interrupted(_ n: Notification) {
        if let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
           raw == AVAudioSession.InterruptionType.ended.rawValue {
            try? AVAudioSession.sharedInstance().setActive(true)
            player?.play()
        }
    }

    @objc func tick() {
        let now = Date()
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: now)
        let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        let dayKey = String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let wd = (c.weekday ?? 1) - 1
        let list = Scheduler.stored()

        for a in list {
            guard let on = a["on"] as? Bool, on,
                  (a["bed"] as? Bool) != true,
                  let id = a["id"] as? String else { continue }
            let t = a["time"] as? String ?? ""
            let days = a["days"] as? [Int] ?? []
            let mark = id + dayKey + hm
            if t == hm && (days.isEmpty || days.contains(wd)) && !fired.contains(mark) {
                fired.insert(mark)
                if (a["skip"] as? String) == dayKey { continue }
                ring(a)
            }
        }
        if fired.count > 300 { fired.removeAll() }

        let sec = Calendar.current.component(.second, from: now)
        if sec >= 54 {
            let nm = now.addingTimeInterval(60)
            let nc = Calendar.current.dateComponents([.hour, .minute, .weekday], from: nm)
            let nhm = String(format: "%02d:%02d", nc.hour ?? 0, nc.minute ?? 0)
            let nwd = (nc.weekday ?? 1) - 1
            let bucket = String(Int(nm.timeIntervalSince1970 / 3600))
            for a in list {
                guard let on = a["on"] as? Bool, on,
                      (a["bed"] as? Bool) != true,
                      let id = a["id"] as? String else { continue }
                let days = a["days"] as? [Int] ?? []
                let pm = id + nhm + bucket
                if (a["time"] as? String) == nhm && (days.isEmpty || days.contains(nwd)) && !precancel.contains(pm) {
                    precancel.insert(pm)
                    Scheduler.dismiss(id)
                }
            }
            if precancel.count > 300 { precancel.removeAll() }
        }

        for (id, d) in snoozeAt where now >= d {
            snoozeAt.removeValue(forKey: id)
            if let a = list.first(where: { ($0["id"] as? String) == id }) { ring(a) }
        }

        if ringingId != nil {
            let el = now.timeIntervalSince(startedAt)
            player?.volume = fade ? Float(min(1.0, 0.2 + el / 60.0)) : 1.0
            if speak && now.timeIntervalSince(lastSpoke) > 60 {
                lastSpoke = now
                let u = AVSpeechUtterance(string: label)
                u.volume = 1.0
                synth.speak(u)
            }
            if el > 1200 { stop() }
        }
    }

    func ringById(_ id: String) {
        if let a = Scheduler.stored().first(where: { ($0["id"] as? String) == id }) { ring(a) }
    }

    func ring(_ a: [String: Any]) {
        guard let id = a["id"] as? String else { return }
        if ringingId == id { return }
        ringingId = id
        startedAt = Date()
        lastSpoke = Date()
        fade = (a["fade"] as? Bool) ?? false
        speak = (a["speak"] as? Bool) ?? false
        var lb = a["label"] as? String ?? ""
        if lb.isEmpty { lb = "Time to wake up" }
        label = lb
        swapPlayer(pat: a["pat"] as? [String: Any])
        player?.volume = fade ? 0.2 : 1.0
        player?.currentTime = 0
        player?.play()
        maxVolume()
        Scheduler.dismiss(id)
        DispatchQueue.main.async { WebVC.requestRing(id) }
    }

    func surface() {
        if let id = ringingId { WebVC.requestRing(id) }
    }

    func dismiss(_ id: String) {
        snoozeAt.removeValue(forKey: id)
        if ringingId == id { stop() }
    }

    func snooze(_ id: String, minutes: Double) {
        if ringingId == id { stop() }
        snoozeAt[id] = Date().addingTimeInterval(minutes * 60)
    }

    func stop() {
        ringingId = nil
        synth.stopSpeaking(at: .immediate)
        swapPlayer(pat: nil)
        player?.volume = 0
        player?.play()
    }

    func swapPlayer(pat: [String: Any]?) {
        player?.stop()
        var p: AVAudioPlayer?
        if let pat = pat, let f = pat["f"] as? [Double], let w = pat["w"] as? String, let data = tone(f, w) {
            p = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
        } else if let u = Bundle.main.url(forResource: "alarm", withExtension: "wav") {
            p = try? AVAudioPlayer(contentsOf: u)
        }
        p?.numberOfLoops = -1
        p?.prepareToPlay()
        player = p
    }

    func maxVolume() {
        DispatchQueue.main.async {
            let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 10, height: 10))
            (UIApplication.shared.delegate as? AppDelegate)?.window?.addSubview(v)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if let s = v.subviews.compactMap({ $0 as? UISlider }).first { s.value = 1.0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { v.removeFromSuperview() }
            }
        }
    }

    func tone(_ f: [Double], _ w: String) -> Data? {
        if f.isEmpty { return nil }
        let ck = f.map { String($0) }.joined(separator: ",") + w
        if let c = cache[ck] { return c }
        let sr = 22050
        let step = 0.55
        let per = Int(Double(sr) * step)
        let on = Int(Double(sr) * 0.45)
        let reps = max(1, Int(ceil(12.0 / (Double(f.count) * step))))
        var pcm = [Int16]()
        pcm.reserveCapacity(per * f.count * reps)
        for _ in 0..<reps {
            for fr in f {
                for i in 0..<per {
                    var v = 0.0
                    if fr > 0 && i < on {
                        let ph = 2.0 * Double.pi * fr * Double(i) / Double(sr)
                        let cyc = fr * Double(i) / Double(sr)
                        switch w {
                        case "square": v = sin(ph) >= 0 ? 1.0 : -1.0
                        case "sawtooth": v = 2.0 * (cyc - floor(cyc + 0.5))
                        case "triangle": v = asin(sin(ph)) * 2.0 / Double.pi
                        default: v = sin(ph)
                        }
                        let env = min(1.0, Double(i) / 200.0, Double(on - i) / 2000.0)
                        v *= env
                    }
                    let clipped = max(-1.0, min(1.0, v * 0.98))
                    pcm.append(Int16(clipped * 32767.0))
                }
            }
        }
        var d = Data()
        func u32(_ x: UInt32) { var y = x.littleEndian; d.append(Data(bytes: &y, count: 4)) }
        func u16(_ x: UInt16) { var y = x.littleEndian; d.append(Data(bytes: &y, count: 2)) }
        let bytes = pcm.count * 2
        d.append("RIFF".data(using: .ascii)!)
        u32(UInt32(36 + bytes))
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(sr)); u32(UInt32(sr * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!)
        u32(UInt32(bytes))
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        cache[ck] = d
        return d
    }
}
