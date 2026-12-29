package vn.hunghd.flutterdownloader

/**
 * Decides which waiting task is transferred next.
 *
 * WorkManager starts workers in an unspecified order and delays retried ones,
 * so a worker is only a permission to transfer something: once it gets a slot,
 * it claims the earliest waiting task instead of the one it was created for.
 */
internal object DownloadQueue {
    sealed class Claim {
        data class Found(val task: DownloadTask) : Claim()

        /** Tasks are waiting, but each of them failed a moment ago. */
        object Later : Claim()
        object Nothing : Claim()
    }

    private val active = HashSet<String>()
    private val stopRequests = HashSet<String>()
    private val deferredUntil = HashMap<String, Long>()
    private val episodePattern = Regex("_S(\\d+)E(\\d+)_")

    /** [loadTasks] runs under the lock, so a task cannot be claimed twice. */
    @Synchronized fun claim(allowCellular: Boolean, now: Long, loadTasks: () -> List<DownloadTask>): Claim {
        // RUNNING without an active worker was left behind by a killed process.
        val waiting = inOrder(
            loadTasks().filter {
                (it.status == DownloadStatus.ENQUEUED || it.status == DownloadStatus.RUNNING) &&
                    it.taskId !in active && it.allowCellular == allowCellular
            }
        )
        if (waiting.isEmpty()) return Claim.Nothing
        val next = waiting.firstOrNull { (deferredUntil[it.taskId] ?: 0L) <= now } ?: return Claim.Later
        deferredUntil.remove(next.taskId)
        active.add(next.taskId)
        return Claim.Found(next)
    }

    /** Call after the final status of the task is saved. */
    @Synchronized fun finish(taskId: String) {
        active.remove(taskId)
        stopRequests.remove(taskId)
    }

    /** Lets the following tasks go first until [until]. */
    @Synchronized fun defer(taskId: String, until: Long) {
        deferredUntil[taskId] = until
    }

    /** Stops the transfer of a cancelled or paused task, if it is running. */
    @Synchronized fun requestStop(taskId: String) {
        deferredUntil.remove(taskId)
        if (taskId in active) stopRequests.add(taskId)
    }

    @Synchronized fun isStopRequested(taskId: String) = taskId in stopRequests

    /**
     * Subtitles first (small, and an episode is ready only with them), then
     * folders in the order they were added, and episodes by number. Specials
     * (season 0) come after regular seasons.
     */
    fun inOrder(tasks: List<DownloadTask>): List<DownloadTask> {
        val folderPosition = tasks.groupBy { it.savedDir }.mapValues { (_, group) -> group.minOf { it.primaryId } }
        return tasks.sortedWith(
            compareBy<DownloadTask>(
                { if (isSubtitle(it)) 0 else 1 },
                { folderPosition[it.savedDir] },
                { episodeNumber(it).first },
                { episodeNumber(it).second },
                { it.primaryId }
            )
        )
    }

    fun isSubtitle(task: DownloadTask) = task.url.contains("/Subtitles/")

    private fun episodeNumber(task: DownloadTask): Pair<Int, Int> {
        val match = episodePattern.find(task.filename ?: "") ?: return Pair(0, 0)
        val season = match.groupValues[1].toIntOrNull() ?: 0
        return Pair(if (season == 0) Int.MAX_VALUE else season, match.groupValues[2].toIntOrNull() ?: 0)
    }
}
