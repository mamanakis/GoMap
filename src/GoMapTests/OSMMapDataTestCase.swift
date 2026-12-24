//
//  OSMMapDataTestCase.swift
//  GoMapTests
//
//  Created by Wolfgang Timme on 4/15/19.
//  Copyright © 2019 Bryce Cogswell. All rights reserved.
//

import CoreLocation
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

	private func makeGeometryWay(_ points: [(Double, Double)], closed: Bool = false) -> OsmWay {
		let way = mapData.createWay()
		for (x, y) in points {
			let node = mapData.createNode(atLocation: LatLon(latitude: latp2lat(y), longitude: x))
			mapData.addNodeUnsafe(node, to: way, at: way.nodes.count)
		}
		if closed, let first = way.nodes.first {
			mapData.addNodeUnsafe(first, to: way, at: way.nodes.count)
		}
		return way
	}

	private func makeCircle(_ radius: Double, _ degrees: [Double]) -> OsmWay {
		return makeGeometryWay(degrees.map { degree in
			let angle = degree * Double.pi / 180.0
			return (radius * cos(angle), radius * sin(angle))
		}, closed: true)
	}

	private func applyAutomaticCircle(_ way: OsmWay) throws {
		let edit = try mapData.canCircularizeWayAutomatically(way)
		edit()
	}

	private func assertSameLocation(_ actual: LatLon, _ expected: LatLon,
	                                file: StaticString = #filePath, line: UInt = #line)
	{
		XCTAssertEqual(actual.lat, expected.lat, file: file, line: line)
		XCTAssertEqual(actual.lon, expected.lon, file: file, line: line)
	}

	private func cornerCosine(_ way: OsmWay, _ i: Int) -> Double {
		let count = way.nodes.count
		let a = way.nodes[(i + count - 1) % count].latLon
		let b = way.nodes[i].latLon
		let c = way.nodes[(i + 1) % count].latLon
		let u = OSMPoint(x: a.lon - b.lon, y: lat2latp(a.lat) - lat2latp(b.lat))
		let v = OSMPoint(x: c.lon - b.lon, y: lat2latp(c.lat) - lat2latp(b.lat))
		return Dot(u, v) / (hypot(u.x, u.y) * hypot(v.x, v.y))
	}

	func testAutomaticCircularizationUsesRadiusBasedInitialDensity() throws {
		// Four points on a slightly elliptical outline, roughly 102 m radius.
		let way = makeGeometryWay([(0.001, 0), (0, 0.00084), (-0.001, 0), (0, -0.00084)], closed: true)
		let oldNodes = Array(way.nodes.dropLast())
		let start = way.centerPoint()
		let projectedLat = lat2latp(start.lat)
		let projectedRadius = oldNodes.reduce(0.0) { sum, node in
			return sum + hypot(node.latLon.lon - start.lon, lat2latp(node.latLon.lat) - projectedLat)
		} / Double(oldNodes.count)
		let radius = CLLocation(latitude: start.lat, longitude: start.lon).distance(from:
			CLLocation(latitude: latp2lat(projectedLat + projectedRadius), longitude: start.lon))
		let expected = max(6, Int(2.0 * ceil(3.0 * sqrt(radius))))
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, expected)
		XCTAssertTrue(way.isClosed())
	}

	func testAutomaticCircularDetailDoublesTwiceAndStopsAtDensityCeiling() throws {
		let equator = CLLocation(latitude: 0, longitude: 0)
		let referenceRadius = equator.distance(from: CLLocation(latitude: latp2lat(0.001), longitude: 0))
		// A radius slightly above 100 m gives a whole-node ceiling of 240.
		let r = 0.001 * 100.25 / referenceRadius
		let way = makeCircle(r, (0..<60).map { Double($0) * 6.0 })
		let original = Array(way.nodes.dropLast())
		let positions = original.map(\.latLon)
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, 120)
		XCTAssertEqual(way.nodes[1].latLon.lon, r * cos(Double.pi / 60.0), accuracy: 1e-7)
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, 240)
		let atCeiling = way.nodes.map(\.ident)
		let atCeilingPositions = way.nodes.map(\.latLon)
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.map(\.ident), atCeiling)
		for (node, position) in zip(way.nodes, atCeilingPositions) { assertSameLocation(node.latLon, position) }
		for (node, position) in zip(original, positions) {
			XCTAssertTrue(way.nodes.contains(where: { $0 === node }))
			assertSameLocation(node.latLon, position)
		}
	}

	func testCircularDetailAddsOnePointPerGapToRegularTwelveNodeCircle() throws {
		let way = makeCircle(0.00004, (0..<12).map { Double($0) * 30.0 })
		let before = Array(way.nodes.dropLast())
		let coords = before.map(\.latLon)
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, 24)
		for i in before.indices {
			XCTAssertTrue(way.nodes[i * 2] === before[i])
			assertSameLocation(way.nodes[i * 2].latLon, coords[i])
		}
	}

	func testCircularDetailRedistributesOnlyUnprotectedNodesAndKeepsJunctions() throws {
		let way = makeCircle(0.0009, [0, 10, 90, 140, 210, 300])
		let original = Array(way.nodes.dropLast())
		let positions = original.map(\.latLon)
		let shared = original[0]
		let branchA = makeGeometryWay([(0.002, 0.001)])
		let branchB = makeGeometryWay([(0.002, -0.001)])
		mapData.addNodeUnsafe(shared, to: branchA, at: branchA.nodes.count)
		mapData.addNodeUnsafe(shared, to: branchB, at: branchB.nodes.count)
		mapData.setTags(["highway": "crossing"], for: original[3])

		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, 12)
		XCTAssertTrue(branchA.nodes.last === shared)
		XCTAssertTrue(branchB.nodes.last === shared)
		assertSameLocation(shared.latLon, positions[0])
		assertSameLocation(original[3].latLon, positions[3])
		XCTAssertNotEqual(original[1].latLon.lon, positions[1].lon)
		// The first arc contains six equally spaced segments from 0° to 140°.
		for i in 1..<6 {
			let loc = way.nodes[i].latLon
			let angle = atan2(lat2latp(loc.lat), loc.lon) * 180.0 / Double.pi
			XCTAssertEqual(angle, Double(i) * 140.0 / 6.0, accuracy: 0.02)
		}
		let oldIDs = Set(original.map(\.ident))
		let survivingIDs = way.nodes.dropLast().map(\.ident).filter { oldIDs.contains($0) }
		XCTAssertEqual(survivingIDs, original.map(\.ident))
	}

	func testCircularDetailSkipsShortGapsAndSharedEdges() throws {
		let way = makeCircle(0.0001, [0, 0.01, 70, 140, 210, 280])
		let shortEnd = way.nodes[1]
		let commonA = way.nodes[3]
		let commonB = way.nodes[4]
		mapData.setTags(["barrier": "gate"], for: way.nodes[0])
		mapData.setTags(["barrier": "gate"], for: shortEnd)
		let other = mapData.createWay()
		mapData.addNodeUnsafe(commonA, to: other, at: 0)
		mapData.addNodeUnsafe(commonB, to: other, at: 1)

		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count - 1, 10)
		XCTAssertTrue(way.nodes[1] === shortEnd)
		let i = try XCTUnwrap(way.nodes.firstIndex(where: { $0 === commonA }))
		XCTAssertTrue(way.nodes[i + 1] === commonB)
		XCTAssertEqual(other.nodes.count, 2)
	}

	func testCircularDetailStopsAtOSMWayLimitIncludingClosure() throws {
		let way = makeCircle(0.12, (0..<1200).map { Double($0) * 0.3 })
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count, 2000)
		XCTAssertTrue(way.nodes.first === way.nodes.last)
		try applyAutomaticCircle(way)
		XCTAssertEqual(way.nodes.count, 2000)
	}

	func testOrthogonalizeOpenLOnlyMovesMiddleNode() throws {
		let way = makeGeometryWay([(0, 0), (0.0001, 0), (0.00011, 0.0001)])
		let endpoints = [way.nodes[0].latLon, way.nodes[2].latLon]
		let edit = try mapData.canOrthogonalizeWay(way)
		edit()
		XCTAssertFalse(way.isClosed())
		XCTAssertEqual(way.nodes.count, 3)
		assertSameLocation(way.nodes[0].latLon, endpoints[0])
		assertSameLocation(way.nodes[2].latLon, endpoints[1])
		XCTAssertEqual(cornerCosine(way, 1), 0, accuracy: 0.002)
	}

	func testOrthogonalizeOpenLIgnoresOtherAnglesAndProtectedMiddle() throws {
		for (x, y, protect) in [(0.0, 0.0001, false), (0.0002, 0.000006, false), (0.00011, 0.0001, true)] {
			let way = makeGeometryWay([(0, 0), (0.0001, 0), (x, y)])
			if protect { mapData.setTags(["barrier": "gate"], for: way.nodes[1]) }
			let original = way.nodes.map(\.latLon)
			let edit = try mapData.canOrthogonalizeWay(way)
			edit()
			for (node, coordinate) in zip(way.nodes, original) { assertSameLocation(node.latLon, coordinate) }
		}
	}

	func testOrthogonalizeOpenUKeepsProtectedEndpointsAndStaysOpen() throws {
		let way = makeGeometryWay([(0, 0), (0.000007, 0.0001), (0.000106, 0.000095), (0.000102, 0)])
		let first = way.nodes[0]
		let other = makeGeometryWay([(-0.0001, 0)])
		mapData.addNodeUnsafe(first, to: other, at: other.nodes.count)
		mapData.setTags(["barrier": "gate"], for: way.nodes[3])
		let positions = way.nodes.map(\.latLon)
		let originalIDs = way.nodes.map(\.ident)
		let edit = try mapData.canOrthogonalizeWay(way)
		edit()
		XCTAssertFalse(way.isClosed())
		XCTAssertEqual(way.nodes.map(\.ident), originalIDs)
		XCTAssertTrue(other.nodes.last === first)
		assertSameLocation(way.nodes[0].latLon, positions[0])
		assertSameLocation(way.nodes[3].latLon, positions[3])
		for i in 0..<4 { XCTAssertEqual(cornerCosine(way, i), 0, accuracy: 0.002) }
	}
}
