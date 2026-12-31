package com.hoilai.mm.music

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.text.TextUtils
import android.text.TextPaint
import android.util.AttributeSet
import android.util.TypedValue
import android.view.View

class StatusBarLyricView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : View(context, attrs) {
    private val paint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
    }
    private var displayText = ""
    private var fontSizeSp = 16f
    private var playedColor = 0xFFFFFFFF.toInt()
    private var unplayedColor = 0x99FFFFFF.toInt()
    var progress = 0f
        set(value) {
            field = value.coerceIn(0f, 1f)
            invalidate()
        }

    fun applyStyle(
        text: String,
        fontSize: Float,
        played: Int,
        unplayed: Int,
        nextProgress: Float = progress,
    ) {
        displayText = text
        fontSizeSp = fontSize.coerceIn(8f, 48f)
        playedColor = played
        unplayedColor = unplayed
        progress = nextProgress
        paint.textSize = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_SP,
            fontSizeSp,
            resources.displayMetrics,
        )
        requestLayout()
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val height = (paint.fontMetrics.bottom - paint.fontMetrics.top).toInt().coerceAtLeast(1)
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), height)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (displayText.isEmpty()) return
        val text = TextUtils.ellipsize(
            displayText,
            paint,
            width.toFloat(),
            TextUtils.TruncateAt.END,
        ).toString()
        val baseline = height / 2f - (paint.ascent() + paint.descent()) / 2f
        val center = width / 2f
        val textWidth = paint.measureText(text)
        val textStart = center - textWidth / 2f
        paint.color = unplayedColor
        canvas.drawText(text, center, baseline, paint)
        if (progress > 0f) {
            canvas.save()
            canvas.clipRect(
                textStart,
                0f,
                textStart + textWidth * progress,
                height.toFloat(),
            )
            paint.color = playedColor
            canvas.drawText(text, center, baseline, paint)
            canvas.restore()
        }
    }
}
