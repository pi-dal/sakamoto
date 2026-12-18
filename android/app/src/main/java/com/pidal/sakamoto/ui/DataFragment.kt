package com.pidal.sakamoto.ui

import android.os.Bundle
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.pidal.sakamoto.R
import com.pidal.sakamoto.command.CommandClientRuntime
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch

/** Reuses up to [maxRows] view slots in-place so connection ticks never rebuild the section. */
internal class RecentConnectionsController<V>(
    private val maxRows: Int = 20,
    private val setEmptyVisible: (Boolean) -> Unit,
    private val createSlot: (index: Int) -> V,
    private val bindSlot: (slot: V, row: CommandClientRuntime.ConnectionRow) -> Unit,
    private val setSlotVisible: (slot: V, visible: Boolean) -> Unit,
) {
    private val slots = mutableListOf<V>()
    private val bound = mutableListOf<CommandClientRuntime.ConnectionRow?>()
    private var activeCount = 0

    fun submit(rows: List<CommandClientRuntime.ConnectionRow>) {
        val visibleCount = minOf(rows.size, maxRows)
        setEmptyVisible(visibleCount == 0)
        for (i in 0 until visibleCount) {
            val row = rows[i]
            if (i >= slots.size) {
                slots.add(createSlot(i))
                bound.add(null)
            }
            if (bound[i] != row) {
                bindSlot(slots[i], row)
                bound[i] = row
            }
            setSlotVisible(slots[i], true)
        }
        for (i in visibleCount until activeCount) {
            setSlotVisible(slots[i], false)
        }
        activeCount = visibleCount
    }
}

/** Live traffic page: measurements are rows, explanatory copy stays outside them. */
class DataFragment : androidx.fragment.app.Fragment() {
    private class RowSlot(
        val rowView: GroupedPage.Row,
        val dividerView: View?,
        var boundRow: CommandClientRuntime.ConnectionRow? = null,
    )

    override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?): View =
        android.widget.FrameLayout(requireContext())

    override fun onViewCreated(view: View, state: Bundle?) {
        super.onViewCreated(view, state)
        val page = GroupedPage(requireContext())
        val traffic = page.section(getString(R.string.data_section_traffic))
        val connections = page.setting(traffic, getString(R.string.data_connections))
        val uplink = page.setting(traffic, getString(R.string.data_uplink))
        val downlink = page.setting(traffic, getString(R.string.data_downlink))
        val groups = page.section(getString(R.string.data_section_routing))
        val groupRow = page.setting(groups, getString(R.string.data_active_group))
        val recent = page.section(getString(R.string.data_recent_connections))
        val emptyRow = page.setting(recent, getString(R.string.ux_tg_no_connections))
        val recentController = RecentConnectionsController<RowSlot>(
            maxRows = 20,
            setEmptyVisible = { visible ->
                emptyRow.visibility = if (visible) View.VISIBLE else View.GONE
            },
            createSlot = { index ->
                val divider = if (index > 0) {
                    page.divider(recent)
                    recent.getChildAt(recent.childCount - 1)
                } else null
                lateinit var slot: RowSlot
                val rowView = GroupedPage.Row(
                    context = requireContext(),
                    title = "",
                    detail = "",
                    icon = R.drawable.ic_link,
                    navigates = true,
                    action = { slot.boundRow?.let(::showConnectionDialog) },
                )
                recent.addView(rowView, LinearLayout.LayoutParams(-1, -2))
                slot = RowSlot(rowView, divider)
                slot
            },
            bindSlot = { slot, row ->
                slot.boundRow = row
                val closed = if (row.closed) " · " + getString(R.string.ux_pages_connection_closed) else ""
                val detail = row.outbound + closed
                slot.rowView.label.text = row.name
                slot.rowView.detail(detail)
                slot.rowView.minimumHeight = page.dp(if (detail.isEmpty()) 64 else 72)
            },
            setSlotVisible = { slot, visible ->
                val visibility = if (visible) View.VISIBLE else View.GONE
                slot.dividerView?.visibility = visibility
                slot.rowView.visibility = visibility
            },
        )
        val tailnet = page.section()
        page.setting(tailnet, getString(R.string.data_tailscale_entry), icon = R.drawable.ic_sync) {
            (requireActivity() as com.pidal.sakamoto.MainActivity).openChild(
                TailscaleFragment(),
                getString(R.string.settings_tailscale_entry),
            )
        }
        (view as android.widget.FrameLayout).addView(page.root)

        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                CommandClientRuntime.setDataVisible(true)
                try {
                    coroutineScope {
                        launch {
                            CommandClientRuntime.statusFlow.collect { status ->
                                if (status == null) {
                                    connections.detail("—")
                                    uplink.detail("—")
                                    downlink.detail("—")
                                } else {
                                    connections.detail(getString(R.string.data_connection_value, status.connectionsIn, status.connectionsOut))
                                    uplink.detail(formatBytes(status.uplink))
                                    downlink.detail(formatBytes(status.downlink))
                                }
                            }
                        }
                        launch {
                            CommandClientRuntime.groupsSummaryFlow.collect { summary ->
                                groupRow.detail(summary.ifEmpty { "—" })
                            }
                        }
                        launch {
                            CommandClientRuntime.connectionsFlow.collect { rows ->
                                recentController.submit(rows)
                            }
                        }
                    }
                } finally {
                    CommandClientRuntime.setDataVisible(false)
                }
            }
        }
    }

    private fun showConnectionDialog(row: CommandClientRuntime.ConnectionRow) {
        val dialog = MaterialAlertDialogBuilder(requireContext())
            .setTitle(row.name)
            .setMessage("${getString(R.string.data_target)}: ${row.destination}\n${getString(R.string.data_source)}: ${row.source}\n${getString(R.string.data_outbound)}: ${row.outbound}\n${row.rule}")
            .setNegativeButton(android.R.string.cancel, null)
        if (!row.closed) dialog.setPositiveButton(R.string.data_close_connection) { _, _ ->
            MaterialAlertDialogBuilder(requireContext())
                .setTitle(R.string.data_close_confirm_title).setMessage(R.string.data_close_confirm_message)
                .setNegativeButton(android.R.string.cancel, null)
                .setPositiveButton(R.string.data_close_connection) { _, _ -> CommandClientRuntime.closeConnection(row.id) }
                .show()
        }
        dialog.show()
    }

    private fun formatBytes(value: Long): String = when {
        value < 1024 -> getString(R.string.data_bytes, value)
        value < 1024 * 1024 -> getString(R.string.data_kilobytes, value / 1024.0)
        else -> getString(R.string.data_megabytes, value / (1024.0 * 1024.0))
    }
}
