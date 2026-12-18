package com.pidal.sakamoto.ui

import com.pidal.sakamoto.command.CommandClientRuntime
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DataFragmentConnectionsTest {

    private class FakeSlot(val index: Int) {
        var row: CommandClientRuntime.ConnectionRow? = null
        var visible: Boolean = false
        var bindCount: Int = 0
    }

    private fun sampleRow(i: Int, closed: Boolean = false) = CommandClientRuntime.ConnectionRow(
        id = "id-$i",
        name = "host-$i.example",
        source = "192.0.2.1:${1000 + i}",
        destination = "198.51.100.1:443",
        outbound = "MainProxy",
        rule = "final",
        closed = closed,
    )

    @Test
    fun recentConnectionsControllerReusesSlotsInPlaceAndCapsAt20() {
        var emptyVisible = false
        val slots = mutableListOf<FakeSlot>()

        val controller = RecentConnectionsController<FakeSlot>(
            maxRows = 20,
            setEmptyVisible = { emptyVisible = it },
            createSlot = { index -> FakeSlot(index).also { slots += it } },
            bindSlot = { slot, row ->
                slot.row = row
                slot.bindCount++
            },
            setSlotVisible = { slot, visible -> slot.visible = visible },
        )

        // Initial empty state
        controller.submit(emptyList())
        assertTrue(emptyVisible)
        assertEquals(0, slots.size)

        // 25 rows submitted -> capped at 20 slots created
        val initial25 = (0 until 25).map { sampleRow(it) }
        controller.submit(initial25)
        assertFalse(emptyVisible)
        assertEquals(20, slots.size)
        assertTrue(slots.all { it.visible && it.bindCount == 1 })

        // Re-submit with only slot 3 changed (row #22 changes too, which is outside top 20)
        val updated25 = initial25.toMutableList().apply {
            this[3] = sampleRow(3, closed = true)
            this[22] = sampleRow(22, closed = true)
        }
        controller.submit(updated25)
        assertEquals("No new views should be created", 20, slots.size)
        assertEquals(2, slots[3].bindCount)
        assertTrue(slots[3].row!!.closed)
        for (i in 0 until 20) {
            if (i != 3) assertEquals("Unchanged slot $i must not rebind", 1, slots[i].bindCount)
        }

        // Shrink to 4 rows -> slots 4..19 hidden in-place, not destroyed
        controller.submit(updated25.take(4))
        assertFalse(emptyVisible)
        assertEquals(20, slots.size)
        assertEquals(4, slots.count { it.visible })
        assertTrue((4 until 20).all { !slots[it].visible })

        // Empty again -> empty row visible, all slots hidden
        controller.submit(emptyList())
        assertTrue(emptyVisible)
        assertTrue(slots.none { it.visible })

        // Grow back to 6 rows -> existing slots 0..5 reused (still 20 total slots created)
        controller.submit((0 until 6).map { sampleRow(it) })
        assertFalse(emptyVisible)
        assertEquals(20, slots.size)
        assertEquals(6, slots.count { it.visible })
    }
}
