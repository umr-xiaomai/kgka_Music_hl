package com.hoilai.mm.music

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.os.Build
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import android.text.TextUtils
import android.util.AttributeSet
import android.util.TypedValue
import android.view.View
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.min

/**
 * Custom view that renders multi-line lyrics with a karaoke-style horizontal fill effect.
 * Uses [StaticLayout] for wrapping, ellipsis, and screen-bounded width measurement so long
 * lyrics never overflow past the floating overlay bounds.
 */
class KaraokeTextView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0
) : View(context, attrs, defStyleAttr) {

    private val textPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.LEFT
        isFakeBoldText = true
    }

    private val clipRect = RectF()
    private var textLayout: StaticLayout? = null
    private var lastLayoutWidth = -1
    private var totalLineWidth = 0f
    private var lastHighlightedPx = -1

    private val maxWidthPx: Int = min(
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP, 280f, resources.displayMetrics
        ).toInt(),
        (resources.displayMetrics.widthPixels * 0.72f).toInt().coerceAtLeast(160)
    )

    var text: String = ""
        set(value) {
            if (field != value) {
                field = value
                invalidateLayouts()
                requestLayout()
                invalidate()
            }
        }

    var baseColor: Int = Color.argb(90, 255, 255, 255)
        set(value) {
            if (field != value) {
                field = value
                invalidate()
            }
        }

    var activeColor: Int = Color.WHITE
        set(value) {
            if (field != value) {
                field = value
                invalidate()
            }
        }

    var textSizeSp: Float = 16f
        set(value) {
            if (abs(field - value) > 0.01f) {
                field = value
                val px = TypedValue.applyDimension(
                    TypedValue.COMPLEX_UNIT_SP, value, resources.displayMetrics
                )
                textPaint.textSize = px
                invalidateLayouts()
                requestLayout()
                invalidate()
            }
        }

    /** Progress from 0.0 (nothing highlighted) to 1.0 (fully highlighted). */
    var progress: Float = 0f
        set(value) {
            val clamped = value.coerceIn(0f, 1f)
            val isBoundaryTransition = clamped != field && (clamped == 0f || clamped == 1f)
            if (isBoundaryTransition || abs(field - clamped) > 0.001f) {
                field = clamped
                val total = totalLineWidth
                val nextPx = if (total > 0f) (total * clamped).toInt() else -1
                if (isBoundaryTransition || total <= 0f || nextPx != lastHighlightedPx) {
                    lastHighlightedPx = nextPx
                    invalidate()
                }
            }
        }

    var maxLines: Int = 2
        set(value) {
            val clamped = value.coerceAtLeast(1)
            if (field != clamped) {
                field = clamped
                invalidateLayouts()
                requestLayout()
                invalidate()
            }
        }

    init {
        val px = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_SP, textSizeSp, resources.displayMetrics
        )
        textPaint.textSize = px
        textPaint.color = baseColor
    }

    private fun invalidateLayouts() {
        textLayout = null
        lastLayoutWidth = -1
        totalLineWidth = 0f
        lastHighlightedPx = -1
    }

    private fun buildLayout(availableWidth: Int): StaticLayout {
        val safeWidth = availableWidth.coerceAtLeast(1)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            StaticLayout.Builder.obtain(text, 0, text.length, textPaint, safeWidth)
                .setAlignment(Layout.Alignment.ALIGN_NORMAL)
                .setIncludePad(false)
                .setMaxLines(maxLines)
                .setEllipsize(TextUtils.TruncateAt.END)
                .build()
        } else {
            @Suppress("DEPRECATION")
            StaticLayout(
                TextUtils.ellipsize(text, textPaint, safeWidth * maxLines.toFloat(), TextUtils.TruncateAt.END),
                textPaint,
                safeWidth,
                Layout.Alignment.ALIGN_NORMAL,
                1f,
                0f,
                false
            )
        }
    }

    private fun cacheLayout(layout: StaticLayout, width: Int) {
        textLayout = layout
        lastLayoutWidth = width
        var sum = 0f
        for (i in 0 until layout.lineCount) {
            sum += layout.getLineWidth(i)
        }
        totalLineWidth = sum
        lastHighlightedPx = (sum * progress).toInt()
    }

    private fun ensureLayout(contentWidth: Int) {
        val safeWidth = contentWidth.coerceAtLeast(1)
        if (textLayout != null && lastLayoutWidth == safeWidth) {
            return
        }
        cacheLayout(buildLayout(safeWidth), safeWidth)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val widthMode = MeasureSpec.getMode(widthMeasureSpec)
        val widthSize = MeasureSpec.getSize(widthMeasureSpec)
        val horizontalPadding = paddingLeft + paddingRight

        val maxAllowedWidth = when (widthMode) {
            MeasureSpec.EXACTLY -> widthSize
            MeasureSpec.AT_MOST -> min(widthSize, maxWidthPx)
            else -> maxWidthPx
        }.coerceAtLeast(horizontalPadding + 1)

        val maxContentWidth = (maxAllowedWidth - horizontalPadding).coerceAtLeast(1)
        if (text.isEmpty()) {
            val lineHeight = ceil((textPaint.fontMetrics.bottom - textPaint.fontMetrics.top).toDouble()).toInt()
            val measuredWidth = if (widthMode == MeasureSpec.EXACTLY) widthSize else horizontalPadding
            setMeasuredDimension(measuredWidth, lineHeight + paddingTop + paddingBottom)
            return
        }

        val probe = buildLayout(maxContentWidth)
        var widestLine = 0f
        for (i in 0 until probe.lineCount) {
            val w = probe.getLineWidth(i)
            if (w > widestLine) widestLine = w
        }
        val desiredContentWidth = ceil(widestLine.toDouble()).toInt().coerceIn(1, maxContentWidth)
        val measuredWidth = when (widthMode) {
            MeasureSpec.EXACTLY -> widthSize
            MeasureSpec.AT_MOST -> min(desiredContentWidth + horizontalPadding, maxAllowedWidth)
            else -> desiredContentWidth + horizontalPadding
        }
        val finalContentWidth = (measuredWidth - horizontalPadding).coerceAtLeast(1)
        if (finalContentWidth == maxContentWidth ||
            (probe.lineCount == 1 && probe.getLineLeft(0) == 0f)
        ) {
            cacheLayout(probe, finalContentWidth)
        } else {
            ensureLayout(finalContentWidth)
        }
        val finalLayout = textLayout!!
        val measuredHeight = finalLayout.height + paddingTop + paddingBottom
        setMeasuredDimension(measuredWidth, measuredHeight)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (text.isEmpty()) return

        val contentWidth = (width - paddingLeft - paddingRight).coerceAtLeast(1)
        val contentHeight = (height - paddingTop - paddingBottom).coerceAtLeast(1)
        ensureLayout(contentWidth)
        val layout = textLayout ?: return

        canvas.save()
        canvas.clipRect(
            paddingLeft.toFloat(),
            paddingTop.toFloat(),
            (paddingLeft + contentWidth).toFloat(),
            (paddingTop + contentHeight).toFloat()
        )
        canvas.translate(paddingLeft.toFloat(), paddingTop.toFloat())
        textPaint.color = baseColor
        layout.draw(canvas)

        if (progress > 0f && totalLineWidth > 0f) {
            val lineCount = layout.lineCount
            var remainingHighlight = totalLineWidth * progress
            textPaint.color = activeColor
            for (i in 0 until lineCount) {
                if (remainingHighlight <= 0f) break
                val lineWidth = layout.getLineWidth(i)
                val highlightWidth = min(lineWidth, remainingHighlight)
                val lineTop = layout.getLineTop(i).toFloat()
                val lineBottom = layout.getLineBottom(i).toFloat()
                val lineLeft = layout.getLineLeft(i)
                clipRect.set(lineLeft, lineTop, lineLeft + highlightWidth, lineBottom)
                canvas.save()
                canvas.clipRect(clipRect)
                layout.draw(canvas)
                canvas.restore()
                remainingHighlight -= lineWidth
            }
        }
        canvas.restore()
    }
}
