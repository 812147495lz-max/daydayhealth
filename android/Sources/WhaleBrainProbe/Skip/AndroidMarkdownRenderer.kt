package whale.brain.probe

import android.graphics.Color as AndroidColor
import android.net.Uri
import android.text.method.LinkMovementMethod
import android.widget.TextView
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import io.noties.markwon.AbstractMarkwonPlugin
import io.noties.markwon.LinkResolverDef
import io.noties.markwon.MarkwonConfiguration
import io.noties.markwon.Markwon
import io.noties.markwon.ext.tables.TablePlugin
import skip.ui.ComposeView
import skip.ui.View

// Markwon renders Markdown as native selectable Android text: tables, links,
// headings, blockquotes, code, bold, italic, and numbered/unordered lists.
internal fun View.androidMarkdown(source: String, foreground: skip.ui.Color): View = ComposeView { context ->
    val textColor = foreground.asComposeColor().toArgb()
    val ctx = LocalContext.current
    val markwon = remember(ctx) {
        Markwon.builder(ctx)
            .usePlugin(TablePlugin.create(ctx))
            .usePlugin(object : AbstractMarkwonPlugin() {
                override fun configureConfiguration(builder: MarkwonConfiguration.Builder) {
                    builder.linkResolver { view, link ->
                        when (Uri.parse(link).scheme?.lowercase(java.util.Locale.ROOT)) {
                            "https", "http", "mailto" -> LinkResolverDef().resolve(view, link)
                        }
                    }
                }
            })
            .build()
    }
    AndroidView(
        modifier = context.modifier.fillMaxWidth(),
        factory = { context ->
            TextView(context).apply {
                setTextIsSelectable(true)
                setBackgroundColor(AndroidColor.TRANSPARENT)
                linksClickable = true
                movementMethod = LinkMovementMethod.getInstance()
                setTextSize(android.util.TypedValue.COMPLEX_UNIT_SP, 17f)
            }
        },
        update = { view ->
            view.setTextColor(textColor)
            view.setLinkTextColor(textColor)
            markwon.setMarkdown(view, source)
        }
    )
}
