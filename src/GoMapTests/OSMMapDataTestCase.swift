//
//  OSMMapDataTestCase.swift
//  GoMapTests
//
//  Created by Wolfgang Timme on 4/15/19.
//  Copyright © 2019 Bryce Cogswell. All rights reserved.
//

@testable import Go_Map__
import XCTest

class OSMMapDataTestCase: XCTestCase {
	var mapData: OsmMapData!
	var userDefaults: UserDefaults!

	override func setUp() {
		userDefaults = createDedicatedUserDefaults()
		mapData = OsmMapData()
	}

	override func tearDown() {
		mapData = nil
		userDefaults = nil
	}

	func testSetServerShouldAddThePathSeparatorSuffixIfItDoesNotExist() {
		let hostname = "https://example.com"
		let hostnameWithPathSeparatorSuffix = "\(hostname)/"
		XCTAssertEqual(OsmServer.serverForUrl(string: hostname)?.serverURL.absoluteString,
		               hostnameWithPathSeparatorSuffix)
	}

	func testSetServerShouldNotAddThePathSeparatorSuffixIfItAlreadyExists() {
		let hostname = "https://example.com/"
		XCTAssertEqual(OsmServer.serverForUrl(string: hostname)?.serverURL.absoluteString,
		               hostname)
	}

	// MARK: - Way geometry edits

	private let wayID: Int64 = 10_000

	/// Fixtures are specified in local Mercator coordinates scaled to ground meters at the origin.
	private func geometryWay(_ points: [OSMPoint], closed: Bool = false, latitude: Double = 0,
	                         tagged: [Int] = [], relationNodes: [Int] = [], otherWays: [[Int]] = [],
	                         extra: [OSMPoint] = []) throws -> OsmWay
	{
		let degrees = 180 / (.pi * EarthRadius * cos(latitude * .pi / 180))
		let origin = lat2latp(latitude)
		let nodes: [[String: Any]] = (points + extra).enumerated().map { i, p in
			[
				"id": i + 1,
				"lon": p.x * degrees,
				"lat": latp2lat(origin + p.y * degrees),
				"tags": tagged.contains(i) ? ["source": "synthetic"] : [:]
			]
		}
		let ids = points.indices.map { $0 + 1 } + (closed ? [1] : [])
		var ways: [[String: Any]] = [["id": wayID, "nodes": ids]]
		for (i, indices) in otherWays.enumerated() {
			ways.append(["id": wayID + Int64(i + 1), "nodes": indices.map { $0 + 1 }])
		}
		let members: [[String: Any]] = relationNodes.map { ["type": "node", "ref": $0 + 1, "role": ""] }
		let relations: [[String: Any]] = members.isEmpty ? [] : [
			["id": 20_000, "members": members, "tags": ["type": "collection"]]
		]
		try mapData.initWith(dict: ["nodes": nodes, "ways": ways, "relations": relations])
		return try XCTUnwrap(mapData.ways[wayID])
	}

	private func polar(_ angles: [Double], radii: [Double]) -> [OSMPoint] {
		return zip(angles, radii).map { angle, radius in
			let radians = angle * .pi / 180
			return OSMPoint(x: cos(radians) * radius, y: sin(radians) * radius)
		}
	}

	private func ring(_ count: Int, radius: Double) -> [OSMPoint] {
		return polar((0..<count).map { Double($0) * 360 / Double(count) },
		             radii: Array(repeating: radius, count: count))
	}

	private func circle(_ way: OsmWay, count: Int? = nil) throws {
		// The custom undo manager groups actions by main run-loop turn. Model calls
		// in one test run synchronously, so simulate a separate event for each tap.
		mapData.undoManager.runLoopCounter += 1
		let action = try mapData.canCircularizeWay(way, nodeCount: count)
		action()
	}

	private func square(_ way: OsmWay) throws {
		let action = try mapData.canOrthogonalizeWay(way)
		action()
	}

	private func angle(_ i: Int, in way: OsmWay) throws -> Double {
		let p = way.nodes.map { OSMPoint(x: $0.latLon.lon, y: lat2latp($0.latLon.lat)) }
		return try XCTUnwrap(p[i].angle(prev: p[(i - 1 + p.count) % p.count], next: p[(i + 1) % p.count]))
	}

	func testAutomaticInitialCircleUsesGroundRadiusAndRetainsJunction() throws {
		let points = polar([0, 90, 180, 270], radii: [109, 89, 109, 89])
		let way = try geometryWay(points, closed: true, latitude: 60, otherWays: [[4, 0, 1]],
		                          extra: [OSMPoint(x: 220, y: 0)])
		let junction = way.nodes[0]
		let originalIDs = way.nodes.map(\.ident)
		let originalLocations = way.nodes.map(\.latLon)
		let connection = try XCTUnwrap(mapData.ways[wayID + 1])
		try circle(way)
		XCTAssertEqual(way.nodes.count, 61)
		XCTAssertTrue(way.isClosed())
		XCTAssertTrue(connection.nodes[1] === junction && way.nodes[0] === junction)
		XCTAssertTrue(connection.nodes[2] === way.nodes[1]) // preserve the shared edge as well
		XCTAssertEqual(way.nodes.filter { $0.ident > 0 }.map(\.ident), originalIDs)
		XCTAssertEqual(mapData.undoManager.countUndoGroups, 1)
		let editedIDs = way.nodes.map(\.ident)
		let editedLocations = way.nodes.map(\.latLon)
		mapData.undo()
		XCTAssertEqual(way.nodes.map(\.ident), originalIDs)
		XCTAssertEqual(way.nodes.map(\.latLon), originalLocations)
		mapData.redo()
		XCTAssertEqual(way.nodes.map(\.ident), editedIDs)
		XCTAssertEqual(way.nodes.map(\.latLon), editedLocations)
	}

	func testAutomaticInitialRoundsUpToEvenAndDoesNotThinDenseWays() throws {
		let tiny = try geometryWay(polar([0, 90, 180, 270], radii: [0.25, 0.1, 0.25, 0.1]), closed: true)
		try circle(tiny)
		XCTAssertEqual(tiny.nodes.count, 7)
		let medium = try geometryWay(polar([0, 90, 180, 270], radii: [4.7, 4.3, 4.7, 4.3]), closed: true)
		try circle(medium)
		XCTAssertEqual(medium.nodes.count, 15) // 6 × sqrt(4.5) is between 12 and 14.

		let dense = try geometryWay(ring(24, radius: 1).map { OSMPoint(x: $0.x * 1.2, y: $0.y) }, closed: true)
		let ids = dense.nodes.map(\.ident)
		let original = dense.nodes.map(\.latLon)
		try circle(dense)
		XCTAssertEqual(dense.nodes.map(\.ident), ids)
		XCTAssertNotEqual(dense.nodes.map(\.latLon), original)
	}

	func testExplicitCircularizationStillUsesChosenCount() throws {
		let way = try geometryWay(ring(12, radius: 100), closed: true)
		try circle(way, count: 8)
		XCTAssertEqual(way.nodes.count, 9)
		XCTAssertTrue(way.isClosed())
	}

	func testRegularCircleRefinesAtArcMidpointsAndKeepsOriginals() throws {
		let way = try geometryWay(ring(12, radius: 100), closed: true)
		let originals = way.nodes
		let locations = originals.map(\.latLon)
		try circle(way)
		XCTAssertEqual(way.nodes.count, 25)
		for (i, node) in way.nodes.enumerated() where i.isMultiple(of: 2) {
			XCTAssertTrue(node === originals[i / 2])
			XCTAssertEqual(node.latLon, locations[i / 2])
		}
		let degrees = 180 / (.pi * EarthRadius)
		for i in stride(from: 1, to: way.nodes.count, by: 2) {
			let p = way.nodes[i].latLon
			let expected = Double(i) * .pi / 12
			XCTAssertEqual(p.lon / degrees, 100 * cos(expected), accuracy: 1e-6)
			XCTAssertEqual(lat2latp(p.lat) / degrees, 100 * sin(expected), accuracy: 1e-6)
		}
	}

	func testCircleDoublesTwiceAndCeilingDoesNotAddUndoGroup() throws {
		let way = try geometryWay(ring(60, radius: 100), closed: true)
		let original = way.nodes.map(\.ident)
		try circle(way)
		let first = way.nodes.map(\.ident)
		XCTAssertEqual(first.count, 121)
		try circle(way)
		let second = way.nodes.map(\.ident)
		let locations = way.nodes.map(\.latLon)
		XCTAssertEqual(second.count, 241)
		try circle(way)
		XCTAssertEqual(way.nodes.map(\.ident), second)
		XCTAssertEqual(way.nodes.map(\.latLon), locations)
		XCTAssertEqual(mapData.undoManager.countUndoGroups, 2)
		mapData.undo()
		XCTAssertEqual(way.nodes.map(\.ident), first)
		mapData.undo()
		XCTAssertEqual(way.nodes.map(\.ident), original)
		XCTAssertFalse(mapData.canUndo())
		mapData.redo()
		XCTAssertEqual(way.nodes.map(\.ident), first)
		mapData.redo()
		XCTAssertEqual(way.nodes.map(\.ident), second)
		XCTAssertEqual(way.nodes.map(\.latLon), locations)
	}

	func testNearRoundRingStillRefinesOnNextTapWithoutMovingAnchors() throws {
		let points = polar([0, 36, 101, 210, 254, 277], radii: [100.24, 99.58, 100.01, 100.01, 100.92, 99.21])
		let way = try geometryWay(points, closed: true, tagged: Array(points.indices))
		let originals = way.nodes
		let locations = originals.map(\.latLon)
		for expectedCount in [12, 23] { // references include closure; the short gap is skipped on the first tap
			try circle(way)
			XCTAssertEqual(way.nodes.count, expectedCount)
			XCTAssertEqual(way.nodes.filter { $0.ident > 0 }, originals)
			XCTAssertEqual(originals.map(\.latLon), locations)
		}
	}

	func testUnevenClockwiseRingMovesOnlyFreeNodesIncludingClosureNode() throws {
		let points = polar([0, -15, -99, -160, -235, -280], radii: Array(repeating: 100, count: 6))
		let way = try geometryWay(points, closed: true, tagged: [3], relationNodes: [4],
		                          otherWays: [[1, 6]], extra: [OSMPoint(x: 200, y: 0)])
		let originals = way.nodes
		let locations = originals.map(\.latLon)
		XCTAssertEqual(originals[0].wayCount, 2)
		XCTAssertEqual(originals[1].wayCount, 2) // one reference here, one in the other way
		try circle(way)
		XCTAssertGreaterThan(way.nodes.count, originals.count)
		XCTAssertEqual(way.nodes.filter { $0.ident > 0 }, originals)
		XCTAssertNotEqual(originals[0].latLon, locations[0])
		for i in [1, 3, 4] { XCTAssertEqual(originals[i].latLon, locations[i]) }
		XCTAssertTrue(way.nodes.first === way.nodes.last)
		for (a, b) in zip(way.nodes, way.nodes.dropFirst()) {
			let p = OSMPoint(x: a.latLon.lon, y: lat2latp(a.latLon.lat))
			let q = OSMPoint(x: b.latLon.lon, y: lat2latp(b.latLon.lat))
			XCTAssertLessThan(CrossMag(p, q), 0)
		}
	}

	func testCircleSkipsShortGapAndReversedSharedEdge() throws {
		let points = polar([0, 2, 55, 96, 147, 203, 256, 310], radii: Array(repeating: 100, count: 8))
		let way = try geometryWay(points, closed: true, tagged: [0, 1, 3], relationNodes: [7], otherWays: [[6, 5]])
		let other = try XCTUnwrap(mapData.ways[wayID + 1])
		let otherNodes = other.nodes
		let otherLocations = otherNodes.map(\.latLon)
		try circle(way)
		XCTAssertEqual(way.nodes.count, 15)
		let ids = way.nodes.map(\.ident)
		let protectedEdges: [(Int64, Int64)] = [(1, 2), (6, 7)]
		for (a, b) in protectedEdges {
			let i = try XCTUnwrap(ids.firstIndex(of: a))
			XCTAssertEqual(ids[i + 1], b)
		}
		XCTAssertEqual(other.nodes, otherNodes)
		XCTAssertEqual(other.nodes.map(\.latLon), otherLocations)
	}

	func testCircleUsesWidestGapsWhenLimitedByCeiling() throws {
		var angles = (0..<20).map { Double($0) * 18 }
		angles[1] += 0.72 // first gap is widest; still within the evenly spaced tolerance
		let way = try geometryWay(polar(angles, radii: Array(repeating: 2, count: angles.count)), closed: true)
		let originals = way.nodes
		try circle(way)
		XCTAssertEqual(way.nodes.count, 34) // floor(24 × sqrt(2)) distinct nodes, plus closure
		XCTAssertTrue(way.nodes[0] === originals[0])
		XCTAssertLessThan(way.nodes[1].ident, 0)
		XCTAssertTrue(way.nodes[2] === originals[1])
	}

	func testCircleRespectsTotalReferenceLimit() throws {
		let way = try geometryWay(ring(1001, radius: 10_000), closed: true)
		try circle(way)
		XCTAssertEqual(way.nodes.count, 2000)
		XCTAssertEqual(Set(way.nodes.map(\.ident)).count, 1999)
		let ids = way.nodes.map(\.ident)
		try circle(way)
		XCTAssertEqual(way.nodes.map(\.ident), ids)
		XCTAssertEqual(mapData.undoManager.countUndoGroups, 1)
	}

	func testOpenLSquaresOnlyMiddleAndUndoRedoIsAtomic() throws {
		let way = try geometryWay([.zero, OSMPoint(x: 0.7, y: 10), OSMPoint(x: 10, y: 10)])
		let ids = way.nodes.map(\.ident)
		let original = way.nodes.map(\.latLon)
		try square(way)
		let squared = way.nodes.map(\.latLon)
		XCTAssertEqual(try angle(1, in: way), .pi / 2, accuracy: 1e-7)
		XCTAssertEqual(squared[0], original[0])
		XCTAssertEqual(squared[2], original[2])
		XCTAssertEqual(way.nodes.map(\.ident), ids)
		XCTAssertFalse(way.isClosed())
		XCTAssertEqual(mapData.undoManager.countUndoGroups, 1)
		mapData.undo()
		XCTAssertEqual(way.nodes.map(\.latLon), original)
		mapData.redo()
		XCTAssertEqual(way.nodes.map(\.latLon), squared)
	}

	func testOpenLIgnoresWrongAnglesAndProtectedMiddles() throws {
		let b = OSMPoint(x: 10, y: 0)
		let rightish = [.zero, b, OSMPoint(x: 10.8, y: 10)]
		func assertUnchanged(_ way: OsmWay) throws {
			let original = way.nodes.map(\.latLon)
			try square(way)
			XCTAssertEqual(way.nodes.map(\.latLon), original)
			XCTAssertFalse(mapData.canUndo())
		}
		try assertUnchanged(geometryWay([.zero, b, OSMPoint(x: 5, y: 5)])) // 45°
		try assertUnchanged(geometryWay([.zero, b, OSMPoint(x: 20, y: 0.25)]))
		try assertUnchanged(geometryWay(rightish, tagged: [1]))
		try assertUnchanged(geometryWay(rightish, relationNodes: [1]))
		try assertUnchanged(geometryWay(rightish, otherWays: [[1, 3]], extra: [OSMPoint(x: 13, y: -3)]))
	}

	func testOpenUSquaresWithProtectedEndpointsAndNoClosingEdge() throws {
		let way = try geometryWay([.zero, OSMPoint(x: 0.4, y: 10), OSMPoint(x: 9.6, y: 10.3), OSMPoint(x: 10, y: 0)],
		                          tagged: [0], relationNodes: [3])
		let ids = way.nodes.map(\.ident)
		let original = way.nodes.map(\.latLon)
		try square(way)
		XCTAssertFalse(way.isClosed())
		XCTAssertEqual(way.nodes.map(\.ident), ids)
		XCTAssertEqual(way.nodes[0].latLon, original[0])
		XCTAssertEqual(way.nodes[3].latLon, original[3])
		for i in way.nodes.indices { XCTAssertEqual(try angle(i, in: way), .pi / 2, accuracy: 1e-7) }
	}

	func testOpenURejectsIneligibleOrIncompatibleProtectedGeometry() throws {
		let skew = try geometryWay([.zero, OSMPoint(x: 2, y: 2), OSMPoint(x: 4, y: 2), OSMPoint(x: 6, y: 4)])
		let skewLocations = skew.nodes.map(\.latLon)
		try square(skew)
		XCTAssertEqual(skew.nodes.map(\.latLon), skewLocations)
		XCTAssertFalse(mapData.canUndo())

		let way = try geometryWay([.zero, OSMPoint(x: 0.4, y: 10), OSMPoint(x: 9.6, y: 10.3), OSMPoint(x: 10, y: 0)],
		                          tagged: [0], relationNodes: [3], otherWays: [[1, 4]], extra: [OSMPoint(x: -5, y: 12)])
		let locations = way.nodes.map(\.latLon)
		try square(way)
		XCTAssertEqual(way.nodes.map(\.latLon), locations)
		XCTAssertFalse(mapData.canUndo())
	}

	func testLongerOpenWayDoesNotSquareUnrelatedBend() throws {
		let way = try geometryWay([OSMPoint(x: -8, y: -7), .zero, OSMPoint(x: 0.2, y: 10),
		                           OSMPoint(x: 9.7, y: 10.3), OSMPoint(x: 10, y: 0)])
		let ids = way.nodes.map(\.ident)
		try square(way)
		XCTAssertEqual(way.nodes.map(\.ident), ids)
		XCTAssertFalse(way.isClosed())
		XCTAssertEqual(try angle(2, in: way), .pi / 2, accuracy: 1e-7)
		XCTAssertEqual(try angle(3, in: way), .pi / 2, accuracy: 1e-7)
		XCTAssertGreaterThan(abs(try angle(1, in: way) - .pi / 2), 15 * .pi / 180)
	}
}
