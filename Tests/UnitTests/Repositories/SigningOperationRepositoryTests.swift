import XCTest
@testable import KsignNext

/// CoreDataSigningOperationRepository against an in-memory store:
/// save/fetch round-trip, fetchAll ordering, delete, and the
/// delete-missing error. (Uses `init(context:)` — the initializer
/// the Phase 1 repositories are still missing; see the build log.)
final class SigningOperationRepositoryTests: XCTestCase {

    private var stack: InMemoryCoreDataStack!
    private var repository: CoreDataSigningOperationRepository!

    override func setUp() {
        super.setUp()
        stack = InMemoryCoreDataStack()
        repository = CoreDataSigningOperationRepository(context: stack.viewContext)
    }

    override func tearDown() {
        repository = nil
        stack = nil
        super.tearDown()
    }

    func testSaveFetchRoundTrip() async throws {
        let model = FixtureBuilder.makeSigningOperationModel()
        try await repository.save(model)
        let fetched = try await repository.fetch(id: model.id)
        XCTAssertEqual(fetched, model)
        let all = try await repository.fetchAll()
        XCTAssertEqual(all.count, 1)
    }

    func testFetchMissingReturnsNil() async throws {
        let fetched = try await repository.fetch(id: UUID())
        XCTAssertNil(fetched)
    }

    func testFetchAllSortedByStartDateDescending() async throws {
        let older = FixtureBuilder.makeSigningOperationModel(startDate: Date().addingTimeInterval(-3600))
        let newer = FixtureBuilder.makeSigningOperationModel(startDate: Date())
        try await repository.save(older)
        try await repository.save(newer)
        let all = try await repository.fetchAll()
        XCTAssertEqual(all.map(\.id), [newer.id, older.id])
    }

    func testDeleteRemoves() async throws {
        let model = FixtureBuilder.makeSigningOperationModel()
        try await repository.save(model)
        try await repository.delete(id: model.id)
        let fetched = try await repository.fetch(id: model.id)
        XCTAssertNil(fetched)
        let all = try await repository.fetchAll()
        XCTAssertTrue(all.isEmpty)
    }

    func testDeleteMissingThrowsNotFound() async throws {
        let id = UUID()
        do {
            try await repository.delete(id: id)
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .storage(.notFound(let foundID)) = error else {
                return XCTFail("expected .storage(.notFound), got \(error)")
            }
            XCTAssertEqual(foundID, id.uuidString)
        }
    }
}
