import SwiftUI

// Gráficas dibujadas con Canvas (iOS 15). Swift Charts exige iOS 16.

/// Formato de hora del eje según el idioma y la preferencia 12/24 h del teléfono.
private let hourFormatter: DateFormatter = {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("j")
    return f
}()

/// Curva de ruido de la noche: promedio por minuto con la banda mín–máx, y
/// cada evento como un punto de su color a la altura de su pico. Eje y en dB
/// aproximados; eje x con las horas.
struct NoiseChartView: View {
    let start: Date
    let end: Date
    let minutes: [NoiseMinute]
    let events: [SoundEventRecord]

    var body: some View {
        Canvas { context, size in
            let axisW: CGFloat = 26
            let labelH: CGFloat = 14
            let plot = CGRect(x: axisW, y: 4, width: size.width - axisW, height: size.height - labelH - 4)
            let span = max(60, end.timeIntervalSince(start))
            func x(_ date: Date) -> CGFloat {
                plot.minX + CGFloat(min(max(date.timeIntervalSince(start) / span, 0), 1)) * plot.width
            }

            // Escala vertical en decenas de dB.
            let dbs = minutes.flatMap { [Theme.db($0.dbMin), Theme.db($0.dbMax)] } + events.map { Theme.db($0.dbPeak) }
            let lo = Double(((dbs.min() ?? 20) / 10) * 10)
            let hi = max(lo + 10, Double((((dbs.max() ?? 60) + 9) / 10) * 10))
            func y(_ db: Int) -> CGFloat { plot.maxY - CGFloat((Double(db) - lo) / (hi - lo)) * plot.height }

            let grid = Color.secondary.opacity(0.25)
            var tick = lo
            while tick <= hi {
                let yy = y(Int(tick))
                context.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: yy)); $0.addLine(to: CGPoint(x: plot.maxX, y: yy)) },
                               with: .color(grid), lineWidth: 0.5)
                context.draw(Text("\(Int(tick))").font(.system(size: 9)).foregroundColor(.secondary),
                             at: CGPoint(x: 0, y: yy), anchor: .leading)
                tick += hi - lo > 40 ? 20 : 10
            }

            // Marcas de hora en punto (cada 2 h si la noche es muy larga).
            let cal = Calendar.current
            let every = span > 10 * 3600 ? 2 : 1
            if var hour = cal.nextDate(after: start, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) {
                var i = 0
                while hour < end {
                    if i % every == 0 {
                        let xx = x(hour)
                        context.stroke(Path { $0.move(to: CGPoint(x: xx, y: plot.minY)); $0.addLine(to: CGPoint(x: xx, y: plot.maxY)) },
                                       with: .color(grid), lineWidth: 0.5)
                        context.draw(Text(hourFormatter.string(from: hour)).font(.system(size: 9)).foregroundColor(.secondary),
                                     at: CGPoint(x: xx, y: size.height), anchor: .bottom)
                    }
                    hour = hour.addingTimeInterval(3600)
                    i += 1
                }
            }

            // Banda mín–máx y curva del promedio.
            if minutes.count >= 2 {
                func at(_ m: NoiseMinute) -> Date { start.addingTimeInterval(TimeInterval(m.minuteIndex * 60)) }
                var band = Path()
                band.move(to: CGPoint(x: x(at(minutes[0])), y: y(Theme.db(minutes[0].dbMax))))
                for m in minutes.dropFirst() { band.addLine(to: CGPoint(x: x(at(m)), y: y(Theme.db(m.dbMax)))) }
                for m in minutes.reversed() { band.addLine(to: CGPoint(x: x(at(m)), y: y(Theme.db(m.dbMin)))) }
                band.closeSubpath()
                context.fill(band, with: .color(Theme.moon.opacity(0.2)))

                var line = Path()
                line.move(to: CGPoint(x: x(at(minutes[0])), y: y(Theme.db(minutes[0].dbAvg))))
                for m in minutes.dropFirst() { line.addLine(to: CGPoint(x: x(at(m)), y: y(Theme.db(m.dbAvg)))) }
                context.stroke(line, with: .color(Theme.moon), lineWidth: 1.2)
            }

            // Eventos: primero lo tenue (ambiente/otro), encima lo del cuerpo.
            for e in events.sorted(by: { !$0.effectiveCategory.isBody && $1.effectiveCategory.isBody }) {
                let r: CGFloat = e.effectiveCategory.isBody ? 3 : 1.8
                let c = CGPoint(x: x(e.start), y: y(Theme.db(e.dbPeak)))
                context.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(Theme.color(e.effectiveCategory)))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text("dB"))
    }
}

/// Barras verticales (una por noche) con la fecha debajo y el valor encima.
struct BarChartView: View {
    struct Bar: Identifiable {
        let id: UUID
        let date: Date
        let value: Double
    }

    let bars: [Bar]
    let color: Color
    var format: (Double) -> String = { String(format: "%.0f", $0) }

    var body: some View {
        Canvas { context, size in
            guard !bars.isEmpty else { return }
            let labelH: CGFloat = 14
            let valueH: CGFloat = 12
            let plot = CGRect(x: 0, y: valueH, width: size.width, height: size.height - labelH - valueH)
            let maxValue = max(bars.map(\.value).max() ?? 0, 0.0001)
            let slot = plot.width / CGFloat(bars.count)
            let barW = min(slot * 0.7, 28)
            // Rotular solo algunas fechas si no caben.
            let labelEvery = max(1, Int((CGFloat(bars.count) * 34 / plot.width).rounded(.up)))
            let dateFmt = DateFormatter()
            dateFmt.setLocalizedDateFormatFromTemplate("dM")

            context.stroke(Path { $0.move(to: CGPoint(x: 0, y: plot.maxY)); $0.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY)) },
                           with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
            for (i, bar) in bars.enumerated() {
                let cx = plot.minX + slot * (CGFloat(i) + 0.5)
                let h = CGFloat(bar.value / maxValue) * plot.height
                if h > 0 {
                    context.fill(Path(roundedRect: CGRect(x: cx - barW / 2, y: plot.maxY - h, width: barW, height: h),
                                      cornerRadius: 2),
                                 with: .color(color))
                }
                if bar.value > 0 && bars.count <= 20 {
                    context.draw(Text(format(bar.value)).font(.system(size: 8, weight: .semibold)),
                                 at: CGPoint(x: cx, y: plot.maxY - h - 1), anchor: .bottom)
                }
                if i % labelEvery == 0 {
                    context.draw(Text(dateFmt.string(from: bar.date)).font(.system(size: 9)).foregroundColor(.secondary),
                                 at: CGPoint(x: cx, y: size.height), anchor: .bottom)
                }
            }
        }
    }
}
