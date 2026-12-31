/// One immutable value shared by the children of a view. SwiftUI can compare the
/// snapshot in constant time instead of comparing every row in the value again
/// for each child. A new publication always gets a new identity, even if equal.
@dynamicMemberLookup
final class NativeViewSnapshot<Value>: Equatable {
    let value: Value
    init(_ value: Value) { self.value = value }
    subscript<Member>(dynamicMember keyPath: KeyPath<Value, Member>) -> Member { value[keyPath: keyPath] }
    static func == (lhs: NativeViewSnapshot, rhs: NativeViewSnapshot) -> Bool { lhs === rhs }
}
