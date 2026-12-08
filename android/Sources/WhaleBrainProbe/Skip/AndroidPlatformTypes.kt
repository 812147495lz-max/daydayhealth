package whale.brain.probe

import skip.foundation.Date
import skip.lib.sref

// Skip's integer ranges already provide these names. Date ranges use Kotlin's
// ClosedRange, whose equivalent accessors are start and endInclusive.
internal val ClosedRange<Date>.lowerBound: Date
    get() = start.sref()

internal val ClosedRange<Date>.upperBound: Date
    get() = endInclusive.sref()


internal val String.precomposedStringWithCompatibilityMapping: String
    get() = java.text.Normalizer.normalize(this, java.text.Normalizer.Form.NFKC)

internal fun String.caseInsensitiveCompare(other: String): skip.foundation.ComparisonResult {
    val left = com.ibm.icu.lang.UCharacter.foldCase(this, true)
    val right = com.ibm.icu.lang.UCharacter.foldCase(other, true)
    return when {
        left < right -> skip.foundation.ComparisonResult.orderedAscending
        left > right -> skip.foundation.ComparisonResult.orderedDescending
        else -> skip.foundation.ComparisonResult.orderedSame
    }
}

internal fun String.localizedCaseInsensitiveContains(other: String): Boolean {
    if (other.isEmpty()) return true
    if (isEmpty()) return false
    val collator = com.ibm.icu.text.Collator.getInstance(java.util.Locale.getDefault()) as com.ibm.icu.text.RuleBasedCollator
    collator.strength = com.ibm.icu.text.Collator.SECONDARY
    collator.decomposition = com.ibm.icu.text.Collator.CANONICAL_DECOMPOSITION
    return com.ibm.icu.text.StringSearch(other, java.text.StringCharacterIterator(this), collator).first() != -1
}

internal fun String.range(
    of: String,
    options: skip.foundation.StringCompareOptions,
    range: IntRange? = null
): IntRange? {
    val lower = range?.first ?: 0
    val upper = range?.let { it.last + 1 } ?: length
    require(lower >= 0 && upper <= length && lower <= upper)
    val pattern = if (options.contains(skip.foundation.StringCompareOptions.regularExpression)) of else java.util.regex.Pattern.quote(of)
    val flags = if (options.contains(skip.foundation.StringCompareOptions.caseInsensitive)) java.util.regex.Pattern.CASE_INSENSITIVE or java.util.regex.Pattern.UNICODE_CASE else 0
    val matcher = java.util.regex.Pattern.compile(pattern, flags).matcher(this).region(lower, upper)
    return if (matcher.find()) matcher.start() until matcher.end() else null
}

internal fun String.split(whereSeparator: (Char) -> Boolean): skip.lib.Array<String> {
    val pieces = mutableListOf<String>()
    var start = 0
    for (index in indices) {
        if (whereSeparator(this[index])) {
            if (start < index) pieces.add(substring(start, index))
            start = index + 1
        }
    }
    if (start < length) pieces.add(substring(start))
    return skip.lib.Array(pieces)
}

internal val skip.foundation.StringCompareOptions.Companion.regularExpression: skip.foundation.StringCompareOptions
    get() = skip.foundation.StringCompareOptions(rawValue = 1024u)

internal val skip.ui.EnvironmentValues.dynamicTypeSize: skip.ui.DynamicTypeSize
    @androidx.compose.runtime.Composable get() {
        val scale = androidx.compose.ui.platform.LocalConfiguration.current.fontScale
        return when {
            scale >= 53f / 17f -> skip.ui.DynamicTypeSize.accessibility5
            scale >= 47f / 17f -> skip.ui.DynamicTypeSize.accessibility4
            scale >= 40f / 17f -> skip.ui.DynamicTypeSize.accessibility3
            scale >= 33f / 17f -> skip.ui.DynamicTypeSize.accessibility2
            scale >= 28f / 17f -> skip.ui.DynamicTypeSize.accessibility1
            scale >= 23f / 17f -> skip.ui.DynamicTypeSize.xxxLarge
            scale >= 21f / 17f -> skip.ui.DynamicTypeSize.xxLarge
            scale >= 19f / 17f -> skip.ui.DynamicTypeSize.xLarge
            scale >= 1f -> skip.ui.DynamicTypeSize.large
            scale >= 16f / 17f -> skip.ui.DynamicTypeSize.medium
            scale >= 15f / 17f -> skip.ui.DynamicTypeSize.small
            else -> skip.ui.DynamicTypeSize.xSmall
        }
    }
