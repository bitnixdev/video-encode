import Foundation

@main
struct QueueTests {
    static func main() {
        let model = EncodeModel()
        let files = ["a", "b", "c"].map { URL(fileURLWithPath: "/\($0)") }
        let copy: EncodeModel.Operation = { _, input, _, _ in input }
        model.enqueue(Array(files.prefix(2)), title: "MP4") { _, input, _, _ in
            if input == files[1] { throw EncodeError.message("bad input") }
            return input
        }
        model.enqueue([files[2]], title: "GIF", encode: copy)
        precondition(model.pending.map(\.title) == ["MP4", "GIF"])
        wait(model)
        precondition(model.outputs == [files[0], files[2]])
        precondition(model.failures.count == 1 && model.failures[0].contains("bad input"))

        model.enqueue(files, title: "MP4") { _, _, _, _ in throw EncodeError.cancelled }
        model.cancel()
        model.enqueue(files, title: "GIF", encode: copy)
        wait(model)
        precondition(model.outputs.isEmpty && model.pending.isEmpty)
        precondition(!model.cancelling && model.failures.isEmpty)
        model.enqueue([files[1]], title: "GIF", encode: copy)
        wait(model)
        precondition(model.outputs == [files[1]])
    }

    static func wait(_ model: EncodeModel) {
        let deadline = Date().addingTimeInterval(5)
        while model.busy {
            precondition(Date() < deadline)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
