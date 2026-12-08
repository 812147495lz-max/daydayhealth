package whale.brain.probe

import android.graphics.Paint
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import skip.ui.ComposeView
import skip.ui.View
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.*

internal data class AndroidPlotPoint(
    val x: Double,
    val y: Double,
    val segment: Int,
    val low: Double? = null,
    val high: Double? = null,
)

internal data class AndroidPlotTarget(
    val id: String,
    val x: Double,
    val y: Double,
    val secondaryY: Double? = null,
)

internal enum class AndroidPlotMark { LINE, DASH, FIT, DOT, BAR, BAND, RULE, SELECTED }
internal data class AndroidPlotSeries(
    val points: skip.lib.Array<AndroidPlotPoint>,
    val color: skip.ui.Color,
    val mark: AndroidPlotMark,
    val size: Double = 1.0,
)

// Precomputed pixel-space draw data (R3): paths are built once when the data
// changes, and onDraw only issues draw calls.
private data class LineDraw(val path: Path, val color: Color, val width: Float, val dash: PathEffect?)
private data class DotDraw(val center: Offset, val radius: Float, val color: Color)
private data class BarDraw(val topLeft: Offset, val size: Size, val color: Color)
private data class BandDraw(val path: Path?, val start: Offset?, val end: Offset?, val color: Color)
private data class RuleDraw(val start: Offset, val end: Offset, val color: Color)
private data class PlotDrawData(
    val lines: List<LineDraw>,
    val dots: List<DotDraw>,
    val bars: List<BarDraw>,
    val bands: List<BandDraw>,
    val rules: List<RuleDraw>,
    val selectedX: List<Pair<Float, Color>>,
)

// Lightweight fingerprint of the series contents (R3). The series array is a
// fresh object on every recomposition, so keying remember() on it would
// rebuild the draw data every time. The fingerprint mixes per-series mark,
// size, point count, first / last point and the x / y sums, so any real data
// change (including a mid-array value change) alters it.
private fun plotFingerprint(series: skip.lib.Array<AndroidPlotSeries>): Long {
    var hash = 17L
    fun mix(value: Long) { hash = hash * 31L + value }
    mix(series.collection.size.toLong())
    for (track in series) {
        mix(track.mark.ordinal.toLong())
        mix(track.size.toBits())
        val points = track.points.collection
        mix(points.size.toLong())
        var sumX = 0.0
        var sumY = 0.0
        for (point in points) { sumX += point.x; sumY += point.y }
        mix(sumX.toBits())
        mix(sumY.toBits())
        val first = points.firstOrNull()
        val last = points.lastOrNull()
        if (first != null) { mix(first.x.toBits()); mix(first.y.toBits()); mix(first.segment.toLong()) }
        if (last != null) { mix(last.x.toBits()); mix(last.y.toBits()); mix(last.segment.toLong()) }
    }
    return hash
}

// Builds all pixel-space paths for one fingerprint / size / scale combo.
// Called inside remember(), never from onDraw.
private fun buildPlotDrawData(
    series: skip.lib.Array<AndroidPlotSeries>,
    colors: List<Color>,
    xScale: PlotScale,
    yScale: PlotScale,
    canvasSize: Size,
    edge: Float,
    footer: Float,
    density: Density,
): PlotDrawData {
    val rect = PlotRect(canvasSize.width, canvasSize.height, edge, footer)
    fun x(value: Double) = rect.left + (rect.right - rect.left) * xScale.fraction(value)
    fun y(value: Double) = rect.base - (rect.base - rect.top) * yScale.fraction(value)
    val lines = mutableListOf<LineDraw>()
    val dots = mutableListOf<DotDraw>()
    val bars = mutableListOf<BarDraw>()
    val bands = mutableListOf<BandDraw>()
    val rules = mutableListOf<RuleDraw>()
    val selectedX = mutableListOf<Pair<Float, Color>>()
    for ((index, track) in series.withIndex()) {
        val color = colors[index]
        fun offset(point: AndroidPlotPoint) = Offset(x(point.x), y(point.y))
        when (track.mark) {
            AndroidPlotMark.LINE, AndroidPlotMark.DASH, AndroidPlotMark.FIT -> {
                val dash = when (track.mark) {
                    AndroidPlotMark.DASH -> with(density) { PathEffect.dashPathEffect(floatArrayOf(3.dp.toPx(), 3.dp.toPx())) }
                    AndroidPlotMark.FIT -> with(density) { PathEffect.dashPathEffect(floatArrayOf(5.dp.toPx(), 3.dp.toPx())) }
                    else -> null
                }
                val path = Path()
                var segment: Int? = null
                for (point in track.points) {
                    val position = offset(point)
                    if (point.segment == segment) path.lineTo(position.x, position.y)
                    else path.moveTo(position.x, position.y)
                    segment = point.segment
                }
                lines.add(LineDraw(path, color, with(density) { track.size.dp.toPx() }, dash))
            }
            AndroidPlotMark.DOT -> for (point in track.points)
                dots.add(DotDraw(offset(point), with(density) { sqrt(track.size.toFloat() / PI.toFloat()).dp.toPx() }, color))
            AndroidPlotMark.BAR -> {
                val width = with(density) { min(18.dp.toPx(), (rect.right - rect.left) / track.points.count.coerceAtLeast(1) * 0.6f) }
                for (point in track.points) {
                    val top = y(max(point.y, 0.0))
                    bars.add(BarDraw(Offset(x(point.x) - width / 2, top), Size(width, y(min(point.y, 0.0)) - top), color))
                }
            }
            AndroidPlotMark.BAND -> for (chunk in track.points.groupBy { it.segment }.values) {
                val band = chunk.filter { it.low != null && it.high != null }
                if (band.size > 1) {
                    val path = Path().apply {
                        moveTo(x(band.first().x), y(band.first().high!!))
                        for (point in band.drop(1)) lineTo(x(point.x), y(point.high!!))
                        for (point in band.asReversed()) lineTo(x(point.x), y(point.low!!))
                        close()
                    }
                    bands.add(BandDraw(path, null, null, color))
                } else for (point in band)
                    bands.add(BandDraw(null, Offset(x(point.x), y(point.low!!)), Offset(x(point.x), y(point.high!!)), color))
            }
            AndroidPlotMark.RULE -> for (point in track.points)
                rules.add(RuleDraw(Offset(x(point.x), y(point.low ?: point.y)), Offset(x(point.x), y(point.high ?: point.y)), color))
            AndroidPlotMark.SELECTED -> for (point in track.points)
                selectedX.add(x(point.x) to color)
        }
    }
    return PlotDrawData(lines, dots, bars, bands, rules, selectedX)
}

private data class PlotRect(val width: Float, val height: Float, val left: Float, val bottom: Float) {
    val top: Float get() = left
    val right: Float get() = max(left + 1, width - left * 3)
    val base: Float get() = max(top + 1, height - bottom)
}

private data class PlotScale(val min: Double, val max: Double) {
    val span get() = (max - min).coerceAtLeast(1e-9)
    fun fraction(value: Double) = ((value - min) / span).toFloat()
}

internal fun androidHealthPlot(
    start: Double,
    end: Double,
    series: skip.lib.Array<AndroidPlotSeries>,
    targets: skip.lib.Array<AndroidPlotTarget>,
    zeroBaseline: Boolean,
    onSelection: (String?) -> Unit,
): View = ComposeView { context ->
    val density = LocalDensity.current
    val edge = with(density) { 8.dp.toPx() }
    val footer = with(density) { 27.dp.toPx() }
    val touchDistance = with(density) { 28.dp.toPx() }
    val colors = series.collection.map { it.color.asComposeColor() }
    val axisColor = skip.ui.Color.secondary.asComposeColor()
    val textSize = with(density) { 9.sp.toPx() }
    val text = remember(axisColor, textSize) {
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = axisColor.toArgb()
            this.textSize = textSize
        }
    }
    val xScale = PlotScale(start, end)
    // Fingerprint of the series contents (R3): the series array is a fresh
    // object on every recomposition, so keying on it would rebuild the draw
    // data every time. The fingerprint only changes when the data changes.
    val fingerprint = remember(series) { plotFingerprint(series) }
    val yScale = remember(fingerprint, zeroBaseline) { plotRange(series, zeroBaseline) }
    val selection = rememberUpdatedState(onSelection)
    val ticks = remember(start, end) { dateTicks(start, end) }
    var canvasSize by remember { mutableStateOf(Size.Zero) }
    val drawData = remember(fingerprint, canvasSize, xScale, yScale, colors) {
        buildPlotDrawData(series, colors, xScale, yScale, canvasSize, edge, footer, density)
    }
    Canvas(context.modifier.fillMaxSize().onSizeChanged { canvasSize = it.toSize() }.pointerInput(xScale, yScale, targets, touchDistance, edge, footer) {
        observeChartTaps { tap ->
            val rect = PlotRect(size.width.toFloat(), size.height.toFloat(), edge, footer)
            if (tap.x !in rect.left..rect.right || tap.y !in rect.top..rect.base) return@observeChartTaps
            fun x(value: Double) = rect.left + (rect.right - rect.left) * xScale.fraction(value)
            fun y(value: Double) = rect.base - (rect.base - rect.top) * yScale.fraction(value)
            val nearest = targets.minByOrNull { abs(tap.x - x(it.x)) }
            if (nearest == null || abs(tap.x - x(nearest.x)) > touchDistance) {
                selection.value(null)
            } else {
                val point = targets.asSequence().filter { it.x == nearest.x }.minByOrNull {
                    val first = abs(tap.y - y(it.y))
                    min(first, it.secondaryY?.let { value -> abs(tap.y - y(value)) } ?: first)
                }
                selection.value(point?.id)
            }
        }
    }) {
        val rect = PlotRect(size.width, size.height, edge, footer)
        fun x(value: Double) = rect.left + (rect.right - rect.left) * xScale.fraction(value)
        fun y(value: Double) = rect.base - (rect.base - rect.top) * yScale.fraction(value)
        val grid = axisColor.copy(alpha = 0.18f)
        val step = tickStep(yScale.span / 4)
        var value = ceil(yScale.min / step) * step
        while (value <= yScale.max + step * 0.000001) {
            val row = y(value)
            drawLine(grid, Offset(rect.left, row), Offset(rect.right, row), 0.5.dp.toPx())
            val label = daydayNumber(value, 4)
            drawContext.canvas.nativeCanvas.drawText(label, rect.right + 2.dp.toPx(), row + textSize * 0.35f, text)
            value += step
        }
        for ((time, label) in ticks) {
            val column = x(time)
            if (time != start) drawLine(grid, Offset(column, rect.top), Offset(column, rect.base), 0.5.dp.toPx())
            for ((index, line) in label.lines().withIndex()) {
                val labelX = (column - if (time == start) 0f else text.measureText(line) / 2)
                    .coerceIn(rect.left, max(rect.left, size.width - text.measureText(line)))
                drawContext.canvas.nativeCanvas.drawText(line, labelX, rect.base + textSize * (1.3f + index), text)
            }
        }
        clipRect(left = rect.left, top = rect.top, right = rect.right, bottom = rect.base) {
            // Draw data is precomputed in remember() (R3); onDraw only
            // issues draw calls here, no path building or groupBy.
            for (line in drawData.lines)
                drawPath(line.path, line.color, style = androidx.compose.ui.graphics.drawscope.Stroke(
                    width = line.width, pathEffect = line.dash))
            for (dot in drawData.dots) drawCircle(dot.color, dot.radius, dot.center)
            for (bar in drawData.bars) drawRect(bar.color, bar.topLeft, bar.size)
            for (band in drawData.bands) {
                if (band.path != null) drawPath(band.path, band.color.copy(alpha = 0.23f))
                else drawLine(band.color.copy(alpha = 0.35f), band.start!!, band.end!!, 1.dp.toPx())
            }
            for (rule in drawData.rules)
                drawLine(rule.color, rule.start, rule.end, 1.dp.toPx())
            for ((sx, scolor) in drawData.selectedX)
                drawLine(scolor, Offset(sx, rect.top), Offset(sx, rect.base), 1.dp.toPx(),
                    pathEffect = PathEffect.dashPathEffect(floatArrayOf(3.dp.toPx(), 3.dp.toPx())))
        }
    }
}

// Leave the down event available to the page scroll and TimelineGesture recognizers.
private suspend fun PointerInputScope.observeChartTaps(onTap: (Offset) -> Unit) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false)
        do {
            val event = awaitPointerEvent()
            val change = event.changes.singleOrNull() ?: return@awaitEachGesture
            if (change.id != down.id || change.isConsumed ||
                (change.position - down.position).getDistance() > viewConfiguration.touchSlop) {
                return@awaitEachGesture
            }
            if (!change.pressed) {
                onTap(change.position)
                return@awaitEachGesture
            }
        } while (true)
    }
}

private fun tickStep(rough: Double): Double {
    val magnitude = 10.0.pow(floor(log10(rough)))
    return (listOf(1.0, 2.0, 2.5, 5.0, 10.0).firstOrNull { it * magnitude >= rough } ?: 10.0) * magnitude
}

private fun plotRange(series: Iterable<AndroidPlotSeries>, zeroBaseline: Boolean): PlotScale {
    val values = series.asSequence().flatMap { it.points.asSequence() }
        .flatMap { listOfNotNull(it.y, it.low, it.high).asSequence() }.filter(Double::isFinite).toList()
    val low = values.minOrNull() ?: 0.0
    val high = values.maxOrNull() ?: 1.0
    val margin = if (high > low) (high - low) * 0.06 else max(abs(high) * 0.06, 0.1)
    return PlotScale(
        if (zeroBaseline && low >= 0) 0.0 else low - margin,
        if (zeroBaseline && high < 0) 0.0 else high + margin,
    )
}

private fun dateTicks(start: Double, end: Double): List<Pair<Double, String>> {
    val zone = ZoneId.systemDefault()
    fun date(epoch: Double) = Instant.ofEpochSecond(epoch.toLong()).atZone(zone)
    val initial = date(start)
    val finish = date(end)
    val span = end - start
    val year = DateTimeFormatter.ofPattern("yyyy年", Locale.SIMPLIFIED_CHINESE)
    val markers = mutableListOf(start to initial.format(year))
    var january = initial.toLocalDate().withDayOfYear(1).plusYears(1).atStartOfDay(zone)
    while (january < finish) {
        val value = january.toEpochSecond().toDouble()
        if (value - start >= span / 7) markers.add(value to january.format(year))
        january = january.plusYears(1)
    }
    val pattern = when {
        span < 2 * 86400 -> "M月d日\nHH:mm"
        span >= 365 * 86400 -> "M月"
        else -> "M月d日"
    }
    val label = DateTimeFormatter.ofPattern(pattern, Locale.SIMPLIFIED_CHINESE)
    val intervals = if (span < 2 * 86400) 3 else 4
    val regular = (1..intervals).map { start + (end - start) * it / intervals }
        .filter { time -> markers.none { abs(it.first - time) < span / 7 } }
    return markers + regular.map { it to date(it).format(label) }
}

internal data class AndroidSleepYear(val slot: Int, val label: String)
internal data class AndroidSleepSlice(
    val slot: Int,
    val row: Int,
    val rowCount: Int,
    val weight: Double,
    val totalWeight: Double,
    val precedingWeight: Double,
    val start: Double,
    val end: Double,
    val color: skip.ui.Color,
)

internal fun androidSleepPlot(
    dayLabels: skip.lib.Array<String>,
    years: skip.lib.Array<AndroidSleepYear>,
    slices: skip.lib.Array<AndroidSleepSlice>,
    series: skip.lib.Array<AndroidPlotSeries>,
    compact: Boolean,
    selectedSlot: Int?,
    onTap: (Int) -> Unit,
): View = ComposeView { context ->
    val density = LocalDensity.current
    val left = with(density) { (if (compact) 34 else 45).dp.toPx() }
    val right = with(density) { 6.dp.toPx() }
    val top = with(density) { 8.dp.toPx() }
    val bottom = with(density) { (if (compact) 16 else 24).dp.toPx() }
    val count = dayLabels.count.coerceAtLeast(1)
    val axis = skip.ui.Color.secondary.asComposeColor()
    val accent = HealthTheme.accent.asComposeColor()
    val sliceColors = slices.associate { it.color to it.color.asComposeColor() }
    val trackColors = series.collection.map { it.color.asComposeColor() }
    val labelSize = with(density) { (if (compact) 9 else 10).sp.toPx() }
    val paint = remember(axis, labelSize) {
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = axis.toArgb()
            textSize = labelSize
        }
    }
    val tapHandler = rememberUpdatedState(onTap)
    Canvas(context.modifier.fillMaxSize().pointerInput(left, right, top, bottom, count) {
        observeChartTaps { tap ->
            val width = (size.width - left - right).coerceAtLeast(1f)
            val offset = tap.x - left
            if (offset >= 0 && offset < width && tap.y >= top && tap.y < size.height - bottom) {
                tapHandler.value((offset / width * count).toInt().coerceIn(0, count - 1))
            }
        }
    }) {
        val width = (size.width - left - right).coerceAtLeast(1f)
        val height = (size.height - top - bottom).coerceAtLeast(1f)
        val slot = width / count
        fun x(index: Double) = left + (index.toFloat() + 0.5f) * slot
        fun y(fraction: Double) = top + fraction.toFloat() * height
        fun label(text: String, x: Float, y: Float, centered: Boolean = true) {
            val start = if (centered) x - paint.measureText(text) / 2 else x
            drawContext.canvas.nativeCanvas.drawText(text, start, y + labelSize * 0.35f, paint)
        }
        if (selectedSlot != null && slices.any { it.slot == selectedSlot })
            drawRect(accent.copy(alpha = 0.12f), Offset(left + selectedSlot * slot, top), Size(slot, height))
        val hours = listOf("12:00", "18:00", "00:00", "06:00", "12:00")
        for ((index, hour) in hours.withIndex()) {
            val row = y(index / 4.0)
            drawLine(axis.copy(alpha = 0.18f), Offset(left, row), Offset(left + width, row), 0.5.dp.toPx())
            label(hour, left / 2, row)
        }
        val labelY = top + height + bottom / 2
        val yearPositions = mutableListOf(left)
        for (year in years) {
            if (year.slot < 0) {
                label(year.label, left, labelY, centered = false)
            } else {
                val column = x(year.slot.toDouble())
                if (column >= yearPositions.last() + 48.dp.toPx()) {
                    yearPositions.add(column)
                    label(year.label, min(size.width - 24.dp.toPx(), column), labelY)
                }
            }
        }
        val labelCount = (width / 56.dp.toPx()).toInt().coerceIn(1, if (compact) 5 else 8)
        val step = ceil(count.toDouble() / labelCount).toInt().coerceAtLeast(1)
        for ((index, day) in dayLabels.withIndex()) {
            val column = x(index.toDouble())
            if (index % step == 0 && column >= left + 55.dp.toPx() &&
                yearPositions.drop(1).all { abs(it - column) >= 44.dp.toPx() })
                label(day, min(size.width - 24.dp.toPx(), column), labelY)
        }
        for (slice in slices) {
            val usable = slot * 0.8f
            val weightUnit = min((if (compact) 6 else 8).dp.toPx(), usable * 0.85f / slice.totalWeight.toFloat())
            val gap = if (slice.rowCount > 1) min(2.dp.toPx(), usable * 0.15f / (slice.rowCount - 1)) else 0f
            val totalWidth = weightUnit * slice.totalWeight.toFloat() + gap * (slice.rowCount - 1)
            val startX = x(slice.slot.toDouble()) - totalWidth / 2 + weightUnit * slice.precedingWeight.toFloat() + gap * slice.row
            drawRect(sliceColors.getValue(slice.color), Offset(startX, y(slice.start)),
                Size(weightUnit * slice.weight.toFloat(), max(1.dp.toPx(), y(slice.end) - y(slice.start))))
        }
        for ((index, track) in series.withIndex()) {
            val path = Path()
            var segment: Int? = null
            for (point in track.points) {
                if (point.segment == segment) path.lineTo(x(point.x), y(point.y))
                else path.moveTo(x(point.x), y(point.y))
                segment = point.segment
            }
            val dash = when (track.mark) {
                AndroidPlotMark.DASH -> PathEffect.dashPathEffect(floatArrayOf(2.dp.toPx(), 3.dp.toPx()))
                AndroidPlotMark.FIT -> PathEffect.dashPathEffect(floatArrayOf(4.dp.toPx(), 3.dp.toPx()))
                else -> null
            }
            drawPath(path, trackColors[index], style = androidx.compose.ui.graphics.drawscope.Stroke(
                width = track.size.dp.toPx(), pathEffect = dash))
        }
    }
}
