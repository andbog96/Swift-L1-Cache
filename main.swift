import Foundation // уже должна быть в тулчейне

// Пытаемся встать на быстрое ядро на макос
#if canImport(Darwin)
import Darwin

let qosError = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
guard qosError == 0 else {
    print("qosError: \(qosError)")
    exit(1)
}
#endif

@inline(never) // Закомментируйте если нельзя убирать инлайнинг
func chase(
    _ p: UnsafePointer<Int>,
    start: Int,
    count: Int
) -> Int {
    var index = start

    for _ in 0..<count {
        // Каждое чтение определяет адрес следующего
        index = p[index]
    }

    return index
}

Probe().run()

final class Probe {
    let clock = ContinuousClock()
    let page = Int(getpagesize())

    var checksum = 0 as UInt

    func consume(_ index: Int) {
        checksum &+= UInt(index)
    }

    // order содержит индексы образующие единственный цикл
    func measure(
        bytes: Int,
        order: [Int],
        repeats: Int = 5
    ) -> Double {
        let word = MemoryLayout<Int>.stride
        let count = (bytes + word - 1) / word

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: count * word,
            alignment: page
        )

        let p = raw.bindMemory(to: Int.self, capacity: count)
        p.initialize(repeating: 0, count: count)

        defer {
            p.deinitialize(count: count)
            raw.deallocate()
        }

        for i in order.indices {
            p[order[i]] = order[(i + 1) % order.count]
        }

        // Прогрев построенной цепочки
        var index = chase(p, start: order[0], count: order.count * 4 + 1)
        consume(index)

        var iterationsCount = max(8191, order.count * 2 + 1)
        let target = Duration.milliseconds(3)

        // Подбираем достаточно длинный замер
        while true {
            let begin = clock.now
            index = chase(p, start: index, count: iterationsCount)
            let elapsed = begin.duration(to: clock.now)

            consume(index)

            if elapsed >= target || iterationsCount >= 16_000_000 {
                break
            }

            iterationsCount = min(iterationsCount * 2 + 1, 16_000_000)
        }

        return (0..<repeats)
            .map { _ in
                let begin = clock.now
                index = chase(p, start: index, count: iterationsCount)
                let elapsed = begin.duration(to: clock.now)

                consume(index)

                return elapsed.secondsDouble * 1e9 / Double(iterationsCount)
            }
            .median
    }

    // Случайный обход всех машинных слов рабочего набора
    func dense(_ bytes: Int) -> Double {
        let order = (
            0..<(bytes / MemoryLayout<Int>.stride)
        )
        .shuffled()

        return measure(bytes: bytes, order: order)
    }

    func capacity() -> Int? {
        // Предварительная нагрузка уменьшает влияние разгона частоты
        let warmup = clock.now

        repeat {
            _ = dense(4096)
        } while warmup.duration(to: clock.now) < .milliseconds(150)

        var sizes = [] as [Int]
        var bytes = 4096

        while bytes <= 1024 * 1024 {
            sizes.append(bytes)

            let increased = bytes * 9 / 8
            let blocks = (increased + 63) / 64
            bytes = blocks * 64
        }

        var measurements = Array(
            repeating: [] as [Double],
            count: sizes.count
        )

        // Меняем порядок размеров, чтобы уменьшить временной дрейф
        for _ in 0..<3 {
            let tests = sizes.indices.shuffled()

            for i in tests {
                measurements[i].append(dense(sizes[i]))
            }
        }

        let rows = sizes.indices.map {
            (
                bytes: sizes[$0],
                ns: measurements[$0].median
            )
        }

        let baseline = rows.prefix(6).map(\.ns).median

        print("\nРабочий набор, КБ | нс/чтение")

        for r in rows {
            print(
                String(
                    format: "%9.1f           %7.3f",
                    Double(r.bytes) / 1024,
                    r.ns
                )
            )
        }

        // Первый устойчивый выход с плато малых рабочих наборов
        // Порог 20%
        for i in 6..<(rows.count - 2) {
            if rows[i].ns > baseline * 1.20 &&
               rows[i + 1].ns > baseline * 1.20 &&
               rows[i + 2].ns > baseline * 1.20 {
                return rows[i - 1].bytes
            }
        }

        return nil
    }

    func lineSize(capacity: Int) -> Int? {
        let word = MemoryLayout<Int>.stride
        let tile = 512
        let groups = max(1024, capacity / 16)
        let offsets = [8, 16, 32, 64, 128, 256]

        var results = Array(
            repeating: [] as [Double],
            count: offsets.count
        )

        for _ in 0..<3 {
            let permutation = (0..<groups).shuffled()
            let tests = offsets.indices.shuffled()

            for test in tests {
                var order = [] as [Int]
                order.reserveCapacity(groups * 2)

                for group in permutation {
                    order.append(group * tile / word)
                    order.append(
                        (group * tile + offsets[test]) / word
                    )
                }

                results[test].append(
                    measure(bytes: groups * tile, order: order)
                )
            }
        }

        let times = results.map(\.median)

        print("\nСмещение в паре, байт | нс/чтение")

        for i in offsets.indices {
            print(
                String(
                    format: "%10d             %7.3f",
                    offsets[i],
                    times[i]
                )
            )
        }

        let jumps = (1..<offsets.count).map {
            times[$0] / times[$0 - 1]
        }

        guard
            let best = jumps.indices.max(
                by: { jumps[$0] < jumps[$1] }
            ),
            jumps[best] > 1.15
        else {
            return nil
        }

        let candidate = best + 1

        // Рост должен сохраняться при больших смещениях
        // и воспроизводиться в трёх независимых проходах
        guard
            times[candidate...].allSatisfy({
                $0 > times[candidate - 1] * 1.10
            }),
            (0..<3).allSatisfy({
                results[candidate][$0] >
                    results[candidate - 1][$0] * 1.10
            })
        else {
            return nil
        }

        return offsets[candidate]
    }

    func associativity(line: Int) -> Int? {
        let word = MemoryLayout<Int>.stride
        let limit = min(32, page / line)

        guard limit >= 4 else {
            return nil
        }

        var ratios = [] as [Double]

        print("\nЛиний | один offset | разные offset | отношение")

        for n in 1...limit {
            var conflict = [] as [Double]
            var control = [] as [Double]

            for trial in 0..<3 {
                let permutation = (0..<n).shuffled()

                let offset = (trial * 7 % (page / line)) * line

                let same = permutation.map {
                    ($0 * page + offset) / word
                }

                let spread = permutation.map {
                    (
                        $0 * page +
                        (offset + $0 * line) % page
                    ) / word
                }

                // Чередуем порядок опыта и контроля
                if trial.isMultiple(of: 2) {
                    conflict.append(
                        measure(bytes: n * page, order: same)
                    )
                    control.append(
                        measure(bytes: n * page, order: spread)
                    )
                } else {
                    control.append(
                        measure(bytes: n * page, order: spread)
                    )
                    conflict.append(
                        measure(bytes: n * page, order: same)
                    )
                }
            }

            let a = conflict.median
            let b = control.median

            ratios.append(a / b)

            print(
                String(
                    format: "%5d    %7.3f        %7.3f        %5.2f",
                    n, a, b, a / b
                )
            )
        }

        for i in 1..<(ratios.count - 2) {
            if ratios[i] > 1.30 &&
               ratios[i + 1] > 1.30 &&
               ratios[i + 2] > 1.30 {
                guard ratios[..<i].allSatisfy({
                    $0 < 1.20
                }) else {
                    return nil
                }

                // Индекс i соответствует i+1 адресам
                // Если замедление началось на A+1, то кандидат A
                return i
            }
        }

        return nil
    }

    func run() {
        let begin = clock.now
        defer {
            let elapsed = begin.duration(to: clock.now)

            print(String(format: "Время: %.2f с", elapsed.secondsDouble))
        }

        print("\nРезультат:")
        defer {
            print("Checksum:", checksum)
        }

        guard let size = capacity() else {
            print("Объём L1D не определён")

            return
        }
        print(String(format: "Объём L1D: ≈ %.1f КБ", Double(size) / 1024))

        guard let line = lineSize(capacity: size) else {
            print("Линия не определены")

            return
        }
        print("Линия: \(line) байт")

        guard let ways = associativity(line: line) else {
            print("Ассоциативность не определена")

            return
        }
        print("Ассоциативность: кандидат \(ways)-way")
    }
}

extension Duration {
    var secondsDouble: Double {
        let (seconds, attoseconds) = components

        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

extension [Double] {
    var median: Element {
        sorted()[count / 2]
    }
}
