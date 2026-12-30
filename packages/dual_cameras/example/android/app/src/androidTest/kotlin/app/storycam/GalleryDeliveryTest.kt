package app.storycam

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Row identification for gallery delivery (issue #284, Stage 4
 * finding 1): delivery must never select a row that is not this
 * take's raw save. [GalleryDelivery.chooseRow] is pure, so the
 * wrong-row shapes are pinned here without MediaStore fixtures.
 */
@RunWith(AndroidJUnit4::class)
class GalleryDeliveryTest {

    private fun row(
        id: Long,
        name: String,
        size: Long?,
        albumPath: String? = "Pictures/StoryCam/",
    ) = GalleryDelivery.CandidateRow(
        id = id,
        displayName = name,
        size = size,
        albumPath = albumPath,
    )

    @Test
    fun preExistingExactNameRowDoesNotShadowSuffixedRawSave() {
        // The blocking case: another video already held the exact
        // name, so Gal saved this take suffixed. The suffixed
        // size match is this take; the exact-name stranger (size
        // mismatch) must never be chosen on name alone.
        val stranger = row(1, "StoryCam_1.mp4", size = 999)
        val rawSave = row(2, "StoryCam_11.mp4", size = 1234)
        val choice = GalleryDelivery.chooseRow(listOf(stranger, rawSave), 1234)
        assertTrue(choice is GalleryDelivery.RowChoice.Chosen)
        assertEquals(2L, (choice as GalleryDelivery.RowChoice.Chosen).row.id)
    }

    @Test
    fun multipleSizeMatchesAreAmbiguousNotNewest() {
        val a = row(1, "StoryCam_1.mp4", size = 1234)
        val b = row(2, "StoryCam_11.mp4", size = 1234)
        assertEquals(
            GalleryDelivery.RowChoice.Ambiguous,
            GalleryDelivery.chooseRow(listOf(a, b), 1234),
        )
    }

    @Test
    fun singleCandidateWithSizeMismatchIsAmbiguous() {
        val stranger = row(1, "StoryCam_1.mp4", size = 999)
        assertEquals(
            GalleryDelivery.RowChoice.Ambiguous,
            GalleryDelivery.chooseRow(listOf(stranger), 1234),
        )
    }

    @Test
    fun unknownRawLengthIsAmbiguousWhenCandidatesExist() {
        val candidate = row(1, "StoryCam_1.mp4", size = 1234)
        assertEquals(
            GalleryDelivery.RowChoice.Ambiguous,
            GalleryDelivery.chooseRow(listOf(candidate), null),
        )
    }

    @Test
    fun rowsOutsideStoryCamAlbumAreNeverChosen() {
        val elsewhere = row(
            1,
            "StoryCam_1.mp4",
            size = 1234,
            albumPath = "Movies/",
        )
        assertEquals(
            GalleryDelivery.RowChoice.None,
            GalleryDelivery.chooseRow(listOf(elsewhere), 1234),
        )
        val noPath = row(2, "StoryCam_1.mp4", size = 1234, albumPath = null)
        assertEquals(
            GalleryDelivery.RowChoice.None,
            GalleryDelivery.chooseRow(listOf(noPath), 1234),
        )
    }

    @Test
    fun moviesStoryCamRowFromFirstBuildIsStillInAlbum() {
        val rawSave = row(
            3,
            "StoryCam_1.mp4",
            size = 1234,
            albumPath = "Movies/StoryCam/",
        )
        val choice = GalleryDelivery.chooseRow(listOf(rawSave), 1234)
        assertTrue(choice is GalleryDelivery.RowChoice.Chosen)
    }

    @Test
    fun noCandidatesMeansInsertPath() {
        assertEquals(
            GalleryDelivery.RowChoice.None,
            GalleryDelivery.chooseRow(emptyList(), 1234),
        )
    }

    @Test
    fun uniqueExactSizeMatchInAlbumIsChosen() {
        val rawSave = row(7, "StoryCam_1.mp4", size = 1234)
        val choice = GalleryDelivery.chooseRow(listOf(rawSave), 1234)
        assertTrue(choice is GalleryDelivery.RowChoice.Chosen)
        assertEquals(7L, (choice as GalleryDelivery.RowChoice.Chosen).row.id)
    }

    @Test
    fun stagingNameNeverMatchesTakeOrClashPattern() {
        val staging = GalleryDelivery.stagingName("StoryCam_1.mp4")
        assertEquals("StoryCam_1.delivering.mp4", staging)
        assertTrue(!Regex("^StoryCam_1\\d+\\.mp4$").matches(staging))
    }
}
