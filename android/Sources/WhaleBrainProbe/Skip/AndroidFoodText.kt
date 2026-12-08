package whale.brain.probe

import com.ibm.icu.lang.UCharacter
import com.ibm.icu.text.BreakIterator
import com.ibm.icu.text.Transliterator
import java.text.NumberFormat
import java.text.ParsePosition
import java.util.Locale
import skip.lib.Array

internal object AndroidFoodText {
    private val nonAlphanumeric = Regex("[^\\p{L}\\p{N}]+")
    private val digits = Regex("\\p{N}+")
    private val whitespace = Regex("\\p{javaWhitespace}|\\p{Z}|\\u0085")
    private val simplifiedFolding = ThreadLocal.withInitial {
        Transliterator.getInstance("Traditional-Simplified; Fullwidth-Halfwidth; NFD; [:Nonspacing Mark:] Remove; NFC")
    }
    private val chineseWords = ThreadLocal.withInitial {
        BreakIterator.getWordInstance(Locale.SIMPLIFIED_CHINESE)
    }

    fun weightText(grams: Double): String = NumberFormat.getNumberInstance().apply {
        isGroupingUsed = false
        maximumFractionDigits = 3
    }.format(grams)

    fun weight(text: String): Double? {
        val position = ParsePosition(0)
        val number = NumberFormat.getNumberInstance().parse(text, position)
        return number?.toDouble()?.takeIf { position.index == text.length }
    }

    fun wordTokens(text: String): Array<String> =
        Array(text.split(nonAlphanumeric).filter { it.isNotEmpty() })

    fun whitespaceTokens(text: String): Array<String> =
        Array(text.split(whitespace).filter { it.isNotEmpty() })

    fun chineseTokens(text: String): Array<String> {
        val iterator = chineseWords.get()!!
        iterator.setText(text)
        val words = mutableListOf<String>()
        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            if (iterator.ruleStatus != BreakIterator.WORD_NONE) {
                words.add(text.substring(start, end))
            }
            start = end
            end = iterator.next()
        }
        return Array(words)
    }

    fun normalize(value: String): String {
        val folded = if (value.all { it.code < 128 }) {
            value.lowercase(Locale.ROOT)
        } else {
            UCharacter.foldCase(simplifiedFolding.get()!!.transliterate(value), true)
        }
        return folded.replace(nonAlphanumeric, "")
    }

    fun scalarValues(value: String): Array<UInt> = Array(value.codePoints().toArray().map { it.toUInt() })

    fun hasIdeographic(value: String): Boolean = value.codePoints().anyMatch { UCharacter.hasBinaryProperty(it, com.ibm.icu.lang.UProperty.IDEOGRAPHIC) }

    fun isNumber(value: String): Boolean = digits.matches(value)
}
