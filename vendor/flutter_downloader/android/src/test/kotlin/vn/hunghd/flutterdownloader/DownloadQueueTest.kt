package vn.hunghd.flutterdownloader

import org.junit.Assert.*
import org.junit.Test

class DownloadQueueTest {
    private fun task(
        id: Int,
        file: String,
        status: DownloadStatus = DownloadStatus.ENQUEUED,
        dir: String = "/show",
        url: String = "http://s/Videos/$id/stream.mp4",
        cellular: Boolean = false
    ) = DownloadTask(
        id, "t$id", status, 0, url, file, dir, "", null, false, false, false, 0L, false, cellular
    )

    private fun episode(id: Int, season: Int, number: Int, status: DownloadStatus = DownloadStatus.ENQUEUED) =
        task(id, "Show_S%03dE%03d_x_720p.mp4".format(season, number), status)

    private fun claimId(tasks: List<DownloadTask>, now: Long = 0, cellular: Boolean = false) =
        (DownloadQueue.claim(cellular, now) { tasks } as? DownloadQueue.Claim.Found)?.task?.taskId

    @Test fun workersTakeEpisodesInOrderWhateverTheRowOrder() {
        val tasks = listOf(episode(4, 1, 4), episode(1, 1, 3), episode(3, 1, 1), episode(2, 1, 2))
        val claimed = (1..4).map { claimId(tasks) }
        claimed.forEach { DownloadQueue.finish(it!!) }
        assertEquals(listOf("t3", "t2", "t1", "t4"), claimed)
    }

    @Test fun interruptedEpisodeGoesBeforeLaterOnes() {
        // Episode 3 was cut off (still marked as running); 4 has been waiting.
        val tasks = listOf(episode(13, 1, 3, DownloadStatus.RUNNING), episode(14, 1, 4))
        assertEquals("t13", claimId(tasks))
        assertEquals("t14", claimId(tasks)) // 13 is active now, not claimed twice
        DownloadQueue.finish("t13"); DownloadQueue.finish("t14")
    }

    @Test fun deferredEpisodeReturnsToItsPlace() {
        val tasks = listOf(episode(23, 1, 3), episode(24, 1, 4), episode(25, 1, 5))
        DownloadQueue.defer("t23", 100)
        assertEquals("t24", claimId(tasks, now = 50))
        assertEquals("t23", claimId(tasks, now = 100))
        DownloadQueue.finish("t23"); DownloadQueue.finish("t24")
        DownloadQueue.defer("t23", 100)
        assertSame(DownloadQueue.Claim.Later, DownloadQueue.claim(false, 50) { tasks.take(1) })
        DownloadQueue.requestStop("t23")
    }

    @Test fun finishedCancelledAndOtherNetworkTasksAreSkipped() {
        val tasks = listOf(
            episode(31, 1, 1, DownloadStatus.COMPLETE),
            episode(32, 1, 2, DownloadStatus.CANCELED),
            episode(33, 1, 3, DownloadStatus.PAUSED),
            episode(34, 1, 4, DownloadStatus.FAILED),
            episode(35, 1, 5)
        )
        assertSame(DownloadQueue.Claim.Nothing, DownloadQueue.claim(true, 0) { tasks })
        assertEquals("t35", claimId(tasks))
        DownloadQueue.finish("t35")
    }

    @Test fun subtitlesThenFoldersThenSeasonsWithSpecialsLast() {
        val special = episode(1, 0, 1)
        val season2 = episode(2, 2, 1)
        val movie = task(3, "Movie_x_720p.mp4", dir = "/movie")
        val season1 = episode(4, 1, 9)
        val subtitle = task(5, "a.srt", dir = "/movie/subs", url = "http://s/Videos/3/3/Subtitles/2/0/Stream.srt")
        assertEquals(
            listOf(subtitle, season1, season2, special, movie),
            DownloadQueue.inOrder(listOf(special, season2, movie, season1, subtitle))
        )
    }

    @Test fun stopRequestReachesOnlyARunningTask() {
        val tasks = listOf(episode(41, 1, 1))
        DownloadQueue.requestStop("t41")
        assertFalse(DownloadQueue.isStopRequested("t41"))
        assertEquals("t41", claimId(tasks))
        DownloadQueue.requestStop("t41")
        assertTrue(DownloadQueue.isStopRequested("t41"))
        DownloadQueue.finish("t41")
        assertFalse(DownloadQueue.isStopRequested("t41"))
    }
}
