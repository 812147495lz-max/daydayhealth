package whale.brain.probe

import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import skip.ui.ComposeView
import skip.ui.View

internal fun View.androidCombineAccessibility(): View =
    composeModifier { it.semantics(mergeDescendants = true) {} }

internal fun View.androidContainAccessibility(): View =
    composeModifier { it.semantics { isTraversalGroup = true } }

internal fun View.androidReplaceAccessibility(label: String, value: String): View =
    composeModifier { it.clearAndSetSemantics {
        contentDescription = label
        stateDescription = value
    } }

internal fun View.androidSelectableText(): View = ComposeView { context ->
    SelectionContainer { this@androidSelectableText.Compose(context) }
}
