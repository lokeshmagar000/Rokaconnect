package com.rokaconnect.portal

import android.content.Context
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.View

/** The small picture card (a photo, or the file type in big letters) that the arrival effects fly in. */
object FxCard {
    /** The picture card with its caption, used by the arrival effects. */
    fun card(ctx: Context, thumb: android.graphics.Bitmap?, title: String, subtitle: String, dp: (Float) -> Int): android.widget.LinearLayout {
        val card = android.widget.LinearLayout(ctx).apply { orientation = android.widget.LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL }
        val frame = android.widget.FrameLayout(ctx).apply {
            background = GradientDrawable().apply { setColor(0xB3FFFFFF.toInt()); cornerRadius = dp(22f).toFloat() }   // a thin light rim
            setPadding(dp(2f), dp(2f), dp(2f), dp(2f)); elevation = dp(10f).toFloat()
        }
        val img: View = if (thumb != null) android.widget.ImageView(ctx).apply {
            setImageBitmap(thumb); scaleType = android.widget.ImageView.ScaleType.CENTER_CROP
            clipToOutline = true; outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(v: View, o: android.graphics.Outline) { o.setRoundRect(0, 0, v.width, v.height, dp(20f).toFloat()) }
            }
        } else android.widget.TextView(ctx).apply {         // not a picture: the file type, big, on cream
            text = (subtitle.ifEmpty { title }).substringAfterLast('.', "FILE").take(4).uppercase(); textSize = 26f; gravity = Gravity.CENTER
            setTextColor(0xFFF0805A.toInt()); typeface = android.graphics.Typeface.DEFAULT_BOLD
            background = GradientDrawable().apply { setColor(0xFFFFF1DE.toInt()); cornerRadius = dp(20f).toFloat() }
        }
        frame.addView(img, android.widget.FrameLayout.LayoutParams(dp(146f), dp(146f)))
        // its own size, not the caption's width (a short caption used to squeeze the picture)
        card.addView(frame, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT))
        val label = android.widget.LinearLayout(ctx).apply {
            orientation = android.widget.LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL; tag = "label"
            background = GradientDrawable().apply { setColor(0x8C000000.toInt()); cornerRadius = dp(14f).toFloat() }
            setPadding(dp(10f), dp(4f), dp(10f), dp(5f))
            addView(android.widget.TextView(ctx).apply { text = title; textSize = 12f; setTextColor(android.graphics.Color.WHITE); typeface = android.graphics.Typeface.DEFAULT_BOLD; maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.MIDDLE; maxWidth = dp(190f) })
            if (subtitle.isNotEmpty()) addView(android.widget.TextView(ctx).apply { text = subtitle; textSize = 10.5f; setTextColor(0xA6FFFFFF.toInt()); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.MIDDLE; maxWidth = dp(170f) })
        }
        card.addView(label, android.widget.LinearLayout.LayoutParams(android.widget.LinearLayout.LayoutParams.WRAP_CONTENT, android.widget.LinearLayout.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8f) })
        return card
    }
}
