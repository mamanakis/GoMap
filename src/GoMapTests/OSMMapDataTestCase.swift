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

	private func makeClosedWay(_ coords: [(Double, Double)]) -> OsmWay {
		let way = mapData.createWay()
		var created: [OsmNode] = []
		for (lat, lon) in coords {
			let node = mapData.createNode(atLocation: LatLon(latitude: lat, longitude: lon))
			created.append(node)
			mapData.addNodeUnsafe(node, to: way, at: way.nodes.count)
		}
		if let first = created.first {
			mapData.addNodeUnsafe(first, to: way, at: way.nodes.count)
		}
		return way
	}

	private func assertEvenlySpacedCircle(_ way: OsmWay, file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertTrue(way.isClosed(), file: file, line: line)
		let uniqueNodes = Array(way.nodes.dropLast())
		XCTAssertGreaterThanOrEqual(uniqueNodes.count, 6, file: file, line: line)
		XCTAssertEqual(Set(uniqueNodes.map(\.ident)).count, uniqueNodes.count, file: file, line: line)

		var center = way.centerPoint()
		center.lat = lat2latp(center.lat)
		let radii = uniqueNodes.map { hypot($0.latLon.lon - center.lon, lat2latp($0.latLon.lat) - center.lat) }
		let avgRadius = radii.reduce(0, +) / Double(radii.count)
		for r in radii {
			XCTAssertEqual(r, avgRadius, accuracy: avgRadius * 1e-6, file: file, line: line)
		}

		let chords = uniqueNodes.indices.map { i -> Double in
			let a = uniqueNodes[i]
			let b = uniqueNodes[(i + 1) % uniqueNodes.count]
			return hypot(b.latLon.lon - a.latLon.lon, lat2latp(b.latLon.lat) - lat2latp(a.latLon.lat))
		}
		let expectedChord = 2 * avgRadius * sin(.pi / Double(uniqueNodes.count))
		for chord in chords {
			XCTAssertEqual(chord, expectedChord, accuracy: avgRadius * 1e-6, file: file, line: line)
		}
	}

	func testCircularizeEnforcesMinimumSixNodesForTinyCircle() throws {
		// ~0.5m radius near equator: 6 * sqrt(0.5) ≈ 4.24 -> clamped to minimum 6 nodes
		let d = 0.0000045
		let way = makeClosedWay([
			(0, d),
			(d, 0),
			(0, -d),
			(-d, 0)
		])
		let action = try mapData.canCircularizeWay(way, nodeCount: 3)
		action()
		XCTAssertEqual(way.nodes.count - 1, 6)
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeIncreasesNodeCountToSixTimesSqrtRadius() throws {
		// ~100m radius at 45° latitude: 6 * sqrt(100) = 60 nodes
		let lat0 = 45.0
		let dLat = 100.0 / 111_320.0
		let dLon = dLat / cos(lat0 * .pi / 180)
		let way = makeClosedWay([
			(lat0 + dLat, 0),
			(lat0, dLon),
			(lat0 - dLat, 0),
			(lat0, -dLon)
		])
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()
		let count = way.nodes.count - 1
		XCTAssertGreaterThanOrEqual(count, 60)
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeEvenlySpacesWayWithDuplicateNodeReference() throws {
		let d = 0.0001
		let n0 = mapData.createNode(atLocation: LatLon(latitude: d, longitude: 0))
		let n1 = mapData.createNode(atLocation: LatLon(latitude: 0, longitude: d))
		let n2 = mapData.createNode(atLocation: LatLon(latitude: -d, longitude: 0))
		let n3 = mapData.createNode(atLocation: LatLon(latitude: 0, longitude: -d))
		let way = mapData.createWay()
		for node in [n0, n1, n2, n1, n3, n0] {
			mapData.addNodeUnsafe(node, to: way, at: way.nodes.count)
		}
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeSecondPassDoublesNodeCount() throws {
		let d = 0.00001
		let way = makeClosedWay([
			(0, d),
			(d, 0),
			(0, -d),
			(-d, 0)
		])
		let first = try mapData.canCircularizeWay(way, nodeCount: 12)
		first()
		XCTAssertEqual(way.nodes.count - 1, 12)
		XCTAssertTrue(mapData.isWayCircular(way))

		let second = try mapData.canCircularizeWay(way, nodeCount: 12)
		second()
		XCTAssertEqual(way.nodes.count - 1, 24)
		assertEvenlySpacedCircle(way)
	}

	func testCircularizeTriangleUsesCircumcircle() throws {
		// Three points on a circle centered at (0, 0) with Mercator radius r = 0.00002
		let r = 0.00002
		let angles = [10.0, 95.0, 230.0]
		let coords = angles.map { deg -> (Double, Double) in
			let rad = deg * .pi / 180.0
			return (latp2lat(cos(rad) * r), sin(rad) * r)
		}
		let way = makeClosedWay(coords)
		let action = try mapData.canCircularizeWay(way, nodeCount: 16)
		action()
		assertEvenlySpacedCircle(way)
		for node in way.nodes.dropLast() {
			let dist = hypot(node.latLon.lon, lat2latp(node.latLon.lat))
			XCTAssertEqual(dist, r, accuracy: r * 1e-5)
		}
	}

	func testCircularizePreventsDoubleLoopForConcaveWay() throws {
		// Way with points pulled past/near the center that could otherwise cause a 4π loop
		let r = 0.00003
		let way = makeClosedWay([
			(r, 0),
			(0.05 * r, 0.05 * r),
			(0, r),
			(-0.05 * r, 0.05 * r),
			(-r, 0),
			(0, -r)
		])
		let action = try mapData.canCircularizeWay(way, nodeCount: 16)
		action()
		assertEvenlySpacedCircle(way)
		XCTAssertTrue(mapData.isWayCircular(way))
	}

	func testCircularizePreservesIntersectingWayBearing() throws {
		let d = 0.00002
		let way = makeClosedWay([
			(d, 0),
			(0, d),
			(-d, 0),
			(0, -d)
		])
		let shared = way.nodes[0]
		// Intersecting way approaching from outside at a 30° angle from north
		let outer = mapData.createNode(atLocation: LatLon(latitude: d * 3.0, longitude: d * 1.0))
		let road = mapData.createWay()
		mapData.addNodeUnsafe(outer, to: road, at: 0)
		mapData.addNodeUnsafe(shared, to: road, at: 1)

		let origBearing = atan2(shared.latLon.lon - outer.latLon.lon,
		                        lat2latp(shared.latLon.lat) - lat2latp(outer.latLon.lat))
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()

		let newBearing = atan2(shared.latLon.lon - outer.latLon.lon,
		                       lat2latp(shared.latLon.lat) - lat2latp(outer.latLon.lat))
		XCTAssertEqual(newBearing, origBearing, accuracy: 1e-6)
		XCTAssertTrue(mapData.isWayCircular(way))
	}

	func testCircularizePreservesInteriorWayVector() throws {
		let d = 0.00002
		let way = makeClosedWay([
			(d * 1.4, 0),
			(0, d),
			(-d, 0),
			(0, -d)
		])
		let shared = way.nodes[0]
		let interior = mapData.createNode(atLocation: LatLon(latitude: d * 0.1, longitude: d * 0.2))
		let spoke = mapData.createWay()
		mapData.addNodeUnsafe(interior, to: spoke, at: 0)
		mapData.addNodeUnsafe(shared, to: spoke, at: 1)

		let origBearing = atan2(shared.latLon.lon - interior.latLon.lon,
		                        lat2latp(shared.latLon.lat) - lat2latp(interior.latLon.lat))
		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()

		let newBearing = atan2(shared.latLon.lon - interior.latLon.lon,
		                       lat2latp(shared.latLon.lat) - lat2latp(interior.latLon.lat))
		XCTAssertEqual(newBearing, origBearing, accuracy: 1e-6)
		XCTAssertTrue(mapData.isWayCircular(way))
	}

	func testCircularizeSplitsMultiLineJunctionOntoCircle() throws {
		let d = 0.00002
		let way = makeClosedWay([
			(d * 1.8, 0),
			(0, d),
			(-d, 0),
			(0, -d)
		])
		let shared = way.nodes[0]
		let outerA = mapData.createNode(atLocation: LatLon(latitude: d * 3.0, longitude: -d * 0.8))
		let outerB = mapData.createNode(atLocation: LatLon(latitude: d * 3.0, longitude: d * 0.8))
		let roadA = mapData.createWay()
		mapData.addNodeUnsafe(outerA, to: roadA, at: 0)
		mapData.addNodeUnsafe(shared, to: roadA, at: 1)
		let roadB = mapData.createWay()
		mapData.addNodeUnsafe(outerB, to: roadB, at: 0)
		mapData.addNodeUnsafe(shared, to: roadB, at: 1)

		let bearingA = atan2(shared.latLon.lon - outerA.latLon.lon,
		                     lat2latp(shared.latLon.lat) - lat2latp(outerA.latLon.lat))
		let bearingB = atan2(shared.latLon.lon - outerB.latLon.lon,
		                     lat2latp(shared.latLon.lat) - lat2latp(outerB.latLon.lat))

		let action = try mapData.canCircularizeWay(way, nodeCount: 16)
		action()

		let endA = roadA.nodes.last!
		let endB = roadB.nodes.last!
		XCTAssertTrue(way.nodes.contains(endA))
		XCTAssertTrue(way.nodes.contains(endB))
		XCTAssertNotEqual(endA.ident, endB.ident)
		let newBearingA = atan2(endA.latLon.lon - outerA.latLon.lon,
		                        lat2latp(endA.latLon.lat) - lat2latp(outerA.latLon.lat))
		let newBearingB = atan2(endB.latLon.lon - outerB.latLon.lon,
		                        lat2latp(endB.latLon.lat) - lat2latp(outerB.latLon.lat))
		XCTAssertEqual(newBearingA, bearingA, accuracy: 1e-6)
		XCTAssertEqual(newBearingB, bearingB, accuracy: 1e-6)
		XCTAssertTrue(mapData.isWayCircular(way))
	}

	func testCircularizeDistributesNodesSmoothlyBetweenPinnedNodes() throws {
		// Two tagged pinned nodes 10° apart on a 12-node circle (target spacing = 30°)
		let r = 0.00002
		let way = makeClosedWay([
			(latp2lat(r), 0),
			(latp2lat(cos(10.0 * .pi / 180.0) * r), sin(10.0 * .pi / 180.0) * r),
			(0, r),
			(latp2lat(-r), 0),
			(0, -r)
		])
		let pinA = way.nodes[0]
		let pinB = way.nodes[1]
		mapData.setTags(["highway": "crossing"], for: pinA)
		mapData.setTags(["highway": "crossing"], for: pinB)

		let action = try mapData.canCircularizeWay(way, nodeCount: 12)
		action()

		XCTAssertTrue(mapData.isWayCircular(way))
		let unique = Array(way.nodes.dropLast())
		let idxA = try XCTUnwrap(unique.firstIndex(of: pinA))
		let idxB = try XCTUnwrap(unique.firstIndex(of: pinB))
		// PinA and PinB are closer than target spacing (30°), so they remain adjacent with 0 interior nodes.
		XCTAssertEqual((idxB - idxA + unique.count) % unique.count, 1)
	}
}
