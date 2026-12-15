@MainActor
final class MainActorFixture<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}
