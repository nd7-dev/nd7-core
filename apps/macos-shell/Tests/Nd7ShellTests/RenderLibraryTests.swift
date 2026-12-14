import CNd7Render
import Testing

struct RenderLibraryTests {
    /// Proves the renderer is linked in and answering, before anything is
    /// drawn with it.
    @Test func theRendererSaysWhichVersionItIs() {
        let version = String(cString: nd7_render_version())

        #expect(!version.isEmpty)
    }
}
