//
//  OsmMapData+Edit.h
//  Go Map!!
//
//  Created by Bryce Cogswell on 7/9/14.
//  Copyright (c) 2014 Bryce Cogswell. All rights reserved.
//

import CoreLocation
import UIKit

// MARK: Rectangularize

private var rectoLowerThreshold = 0.0
private var rectoUpperThreshold = 0.0

extension OsmMapData {

	enum EditError: LocalizedError {
		case text(String)
		/// Tag conflict during node merge. Carries the two tag sets and a closure
		/// that completes the merge when given resolved tags.
		case tagConflict(current: [String: String], incoming: [String: String],
		                 finishMerge: ([String: String]) -> OsmNode)

		public var errorDescription: String? {
			switch self {
			case let .text(text): return text
			case .tagConflict: return NSLocalizedString("The merged nodes contain conflicting tags", comment: "")
			}
		}
	}

	// MARK: canDeleteNode

	// Only for solitary nodes. Otherwise use delete node in way.
	func canDelete(_ node: OsmNode) throws -> EditAction {
		if node.wayCount > 0 || node.parentRelations.count > 0 {
			throw EditError.text(NSLocalizedString("Can't delete node that is part of a relation", comment: ""))
		}
		return {
			self.deleteNodeUnsafe(node)
		}
	}

	// MARK: canDeleteWay

	func canDelete(_ way: OsmWay) throws -> EditAction {
		if way.parentRelations.count > 0 {
			var ok = false
			if way.parentRelations.count == 1 {
				if let relation = way.parentRelations.last {
					if relation.isMultipolygon() {
						ok = true
					} else if relation.isRestriction() {
						// allow deleting if we're both from and to (u-turn)
						let from = relation.member(byRole: "from")
						let to = relation.member(byRole: "to")
						if from?.obj == way, to?.obj == way {
							return {
								self.deleteRelationUnsafe(relation)
								self.deleteWayUnsafe(way)
							}
						}
					}
				}
			}
			if !ok {
				throw EditError
					.text(NSLocalizedString("Can't delete way that is part of a Route or similar relation",
					                        comment: ""))
			}
		}

		return {
			self.deleteWayUnsafe(way)
		}
	}

	// MARK: canDeleteRelation

	func canDelete(_ relation: OsmRelation) throws -> EditAction {
		if relation.isMultipolygon() {
			// okay
		} else if relation.isRestriction() {
			// okay
		} else {
			throw EditError.text(NSLocalizedString("Can't delete relation that is not a multipolygon", comment: ""))
		}

		return {
			self.deleteRelationUnsafe(relation)
		}
	}

	// relations

	// MARK: canAddWayToRelation

	func canAdd(_ obj: OsmBaseObject, to relation: OsmRelation, withRole role: String?) throws -> EditAction {
		var role = role

		if relation.isRoute() {
			// routes need their members to be ordered
			throw EditError.text(NSLocalizedString("Members can't be added to this type of relation", comment: ""))
		}
		if relation.isMultipolygon(), obj.isWay() == nil {
			throw EditError.text(NSLocalizedString("Can only add ways to multipolygons", comment: ""))
		}

		// place an inner/outer way adjacent to a way its connected to, if any, otherwise at the end
		var index = relation.members.count
		if let newWay = obj.isWay(), role == nil || role == "inner" || role == "outer" {
			for (i, m) in relation.members.enumerated() {
				guard let w = m.obj as? OsmWay,
				      m.role == "inner" || m.role == "outer"
				else {
					continue
				}
				if newWay.connectsTo(way: w) != nil {
					if role != nil, role! != m.role {
						throw EditError.text(NSLocalizedString("Cannot connect an inner way to an outer way",
						                                       comment: ""))
					}
					role = m.role // copy the role of the way it's connected to
					index = i + 1
					break
				}
			}
		}

		if role == nil {
			throw EditError.text(NSLocalizedString("Unknown role", comment: "relation role=* tag"))
		}

		return { [self] in
			let newMember = OsmMember(obj: obj, role: role)
			self.addMemberUnsafe(newMember, to: relation, at: index)
		}
	}

	// ways

	// MARK: canAddNodeToWay

	func canAddNode(to way: OsmWay, at index: Int) throws -> EditActionWithNode {
		if way.nodes.count >= 2, index == 0 || index == way.nodes.count {
			// we don't want to extend a way that is a portion of a route relation, polygon, etc.
			for relation in way.parentRelations {
				if relation.isRestriction() {
					// only permissible if extending from/to on the end away from the via node/ways
					let viaList = relation.members(byRole: "via")
					let prevNode = index != 0 ? way.nodes.last : way.nodes[0]
					// disallow extending any via way, or any way touching via node
					for viaMember in viaList {
						let via = viaMember.obj
						if let via = via {
							if let prevNode = prevNode {
								if via.isWay() != nil, via == way || (via.isWay()?.nodes.contains(prevNode) ?? false) {
									throw EditError.text(NSLocalizedString(
										"Extending a 'via' in a Turn Restriction will break the relation",
										comment: ""))
								}
							}
						} else {
							throw EditError.text(NSLocalizedString(
								"The way belongs to a relation that is not fully downloaded",
								comment: ""))
						}
					}
				} else {
					throw EditError.text(NSLocalizedString(
						"Extending a way which belongs to a Route or similar relation may damage the relation",
						comment: ""))
				}
			}
		}
		if way.nodes.count == 2000 {
			throw EditError.text(NSLocalizedString("Maximum way length is 2000 nodes", comment: ""))
		}

		return { [self] node in
			addNodeUnsafe(node, to: way, at: index)
		}
	}

	// MARK: canRemoveObject:fromRelation

	func canRemove(_ obj: OsmBaseObject, from relation: OsmRelation) throws -> EditAction {
		if relation.isRoute() {
			throw EditError.text(NSLocalizedString("Members can't be removed from this type of relation",
			                                       comment: ""))
		}
		return { [self] in
			for index in relation.members.indices.reversed() {
				let member = relation.members[index]
				if member.obj == obj {
					deleteMember(inRelationUnsafe: relation, index: index, deletingRelationIfEmpty: true)
				}
			}
		}
	}

	// MARK: canOrthogonalizeWay

	// Protect anything that is more than an untagged shape node. The closed ring's
	// first node is referenced twice, so check the actual other ways in that case.
	private func keepsGeometryPosition(_ node: OsmNode, in way: OsmWay) -> Bool {
		if !node.tags.isEmpty || !node.parentRelations.isEmpty { return true }
		return node.wayCount > 1 && waysContaining(node).contains(where: { $0 !== way })
	}

	private func geometryPoint(_ loc: LatLon) -> OSMPoint {
		return OSMPoint(x: loc.lon, y: lat2latp(loc.lat))
	}

	private func geometryLocation(_ point: OSMPoint) -> LatLon {
		return LatLon(latitude: latp2lat(point.y), longitude: point.x)
	}

	private func validGeometryLocation(_ loc: LatLon) -> Bool {
		return CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: loc.lat, longitude: loc.lon))
	}

	private func geometryCross(_ a: OSMPoint, _ b: OSMPoint) -> Double {
		return a.x * b.y - a.y * b.x
	}

	private func canOrthogonalizeOpenWay(_ way: OsmWay) throws -> EditAction {
		let nodes = way.nodes
		guard nodes.count >= 3 else {
			throw EditError.text(NSLocalizedString("Requires an open way with at least 3 nodes", comment: ""))
		}
		guard Set(nodes.map(\.ident)).count == nodes.count else { return {} }

		// Solve in local Mercator coordinates. The modulo neighbors model the
		// missing side of a U, without ever adding that side to the map.
		let origin = geometryPoint(nodes[0].latLon)
		let original = nodes.map { Sub(geometryPoint($0.latLon), origin) }
		let count = original.count
		var points = original
		var fixed = nodes.map { keepsGeometryPosition($0, in: way) }
		let angleWindow = 12.0 * Double.pi / 180.0
		let perpendicularTolerance = sin(0.1 * Double.pi / 180.0)
		let minimumLength = 1e-12

		func neighbors(_ i: Int) -> (Int, Int) {
			return ((i + count - 1) % count, (i + 1) % count)
		}

		func corner(_ i: Int, _ p: [OSMPoint]) -> (u: OSMPoint, v: OSMPoint, lu: Double, lv: Double, dot: Double)? {
			let (a, c) = neighbors(i)
			let x = Sub(p[a], p[i])
			let y = Sub(p[c], p[i])
			let lx = hypot(x.x, x.y)
			let ly = hypot(y.x, y.y)
			guard lx.isFinite, ly.isFinite, lx > minimumLength, ly > minimumLength else { return nil }
			let u = Mult(x, 1.0 / lx)
			let v = Mult(y, 1.0 / ly)
			return (u, v, lx, ly, Dot(u, v))
		}

		func makeAction(_ result: [OSMPoint]) -> EditAction {
			let moved = result.indices.filter {
				let delta = Sub(result[$0], original[$0])
				return !fixed[$0] && hypot(delta.x, delta.y) > minimumLength
			}
			let locations = moved.map { geometryLocation(Add(origin, result[$0])) }
			guard !moved.isEmpty, locations.allSatisfy({ validGeometryLocation($0) }) else { return {} }
			return { [self] in
				registerUndoCommentString(NSLocalizedString("Make Rectangular", comment: ""))
				for (index, loc) in zip(moved, locations) { setLatLon(loc, forNode: nodes[index]) }
			}
		}

		let corners = original.indices.compactMap { corner($0, original) }
		guard corners.count == count else { return {} }
		if count == 3 {
			fixed[0] = true
			fixed[2] = true
			let dot = abs(corners[1].dot)
			guard !fixed[1], dot <= sin(angleWindow), dot > perpendicularTolerance else { return {} }
			// The closest right-angle vertex is on the circle with the fixed
			// endpoints as its diameter (Thales' theorem).
			let center = Mult(Add(original[0], original[2]), 0.5)
			let radial = Sub(original[1], center)
			let length = hypot(radial.x, radial.y)
			let diameter = Sub(original[2], original[0])
			guard length > minimumLength else { return {} }
			points[1] = Add(center, Mult(radial, 0.5 * hypot(diameter.x, diameter.y) / length))
			guard let result = corner(1, points), abs(result.dot) <= perpendicularTolerance else { return {} }
			return makeAction(points)
		}

		// Only corners initially close to perpendicular are targets. For each
		// one, project the error along the free vertices' angle gradients;
		// dividing by their squared norms minimizes the local displacement.
		let eligible = original.indices.filter { abs(corners[$0].dot) <= sin(angleWindow) }
		guard !eligible.isEmpty else { return {} }
		for _ in 0..<160 {
			var needsWork = false
			for i in eligible {
				guard let geom = corner(i, points) else { return {} }
				if abs(geom.dot) <= perpendicularTolerance { continue }
				needsWork = true
				let (a, c) = neighbors(i)
				let ga = Mult(Sub(geom.v, Mult(geom.u, geom.dot)), 1.0 / geom.lu)
				let gc = Mult(Sub(geom.u, Mult(geom.v, geom.dot)), 1.0 / geom.lv)
				let gb = Mult(Add(ga, gc), -1.0)
				let free = [(a, ga), (i, gb), (c, gc)].filter { !fixed[$0.0] }
				let weight = free.reduce(0.0) { $0 + Dot($1.1, $1.1) }
				guard weight.isFinite, weight > 0 else { return {} }
				for (index, gradient) in free {
					points[index] = Add(points[index], Mult(gradient, -0.65 * geom.dot / weight))
				}
			}
			if !needsWork { break }
		}

		let finalCorners = points.indices.compactMap { corner($0, points) }
		guard finalCorners.count == count,
		      eligible.allSatisfy({ abs(finalCorners[$0].dot) <= perpendicularTolerance })
		else { return {} }
		let eligibleSet = Set(eligible)
		func angle(_ dot: Double) -> Double { return acos(min(1.0, max(-1.0, dot))) }
		for i in 1..<(count - 1) where !eligibleSet.contains(i) {
			// An unrelated real bend may shift slightly, but don't distort it
			// substantially just to reach the nearby right angles.
			if abs(angle(finalCorners[i].dot) - angle(corners[i].dot)) > angleWindow { return {} }
		}
		for i in 0..<(count - 1) {
			let ratio = finalCorners[i].lv / corners[i].lv
			if ratio < 0.5 || ratio > 1.5 { return {} }
		}
		// Moving a free vertex must not create a self-intersection of real edges.
		for i in 0..<(count - 2) {
			let a = points[i]
			let b = points[i + 1]
			let ab = Sub(b, a)
			for j in (i + 2)..<(count - 1) {
				let c = points[j]
				let d = points[j + 1]
				if max(a.x, b.x) < min(c.x, d.x) || max(c.x, d.x) < min(a.x, b.x)
					|| max(a.y, b.y) < min(c.y, d.y) || max(c.y, d.y) < min(a.y, b.y)
				{ continue }
				let cd = Sub(d, c)
				let abc = geometryCross(ab, Sub(c, a))
				let abd = geometryCross(ab, Sub(d, a))
				let cda = geometryCross(cd, Sub(a, c))
				let cdb = geometryCross(cd, Sub(b, c))
				if min(abc, abd) <= 0, max(abc, abd) >= 0,
				   min(cda, cdb) <= 0, max(cda, cdb) >= 0
				{ return {} }
			}
		}
		return makeAction(points)
	}

	private func filterDotProduct(_ dotp: Double) -> Double {
		if rectoLowerThreshold > abs(dotp) || abs(dotp) > rectoUpperThreshold {
			return dotp
		}
		return 0.0
	}

	private func calcMotion(_ b: OSMPoint, _ i: Int, _ array: [OSMPoint], _ pCorner: inout Int,
	                        _ pDotp: inout Double) -> OSMPoint
	{
		let a = array[(i - 1 + array.count) % array.count]
		let c = array[(i + 1) % array.count]
		var p = Sub(a, b)
		var q = Sub(c, b)

		let origin = OSMPoint.zero
		let scale: Double = 2 * min(p.distanceToPoint(origin), q.distanceToPoint(origin))
		p = p.unitVector()
		q = q.unitVector()

		if p.x.isNaN || q.x.isNaN {
			if pDotp != 0 {
				pDotp = 1.0
			}
			return OSMPoint(x: 0, y: 0)
		}

		var dotp = filterDotProduct(Dot(p, q))

		// nasty hack to deal with almost-straight segments (angle is closer to 180 than to 90/270).
		if array.count > 3 {
			if dotp < -0.707106781186547 {
				// -sin(PI/4)
				dotp += 1.0
			}
		} else {
			// for triangles save the best corner
			if dotp != 0.0, pDotp != 0, abs(Float(dotp)) < Float(pDotp) {
				pCorner = i
				pDotp = Double(abs(Float(dotp)))
			}
		}

		var r = Add(p, q).unitVector()
		r = Mult(r, 0.1 * dotp * scale)
		return r
	}

	private func normalizedDotProduct(_ i: Int, _ points: [OSMPoint]) -> Double {
		let a = points[(i - 1 + points.count) % points.count]
		let b = points[i]
		let c = points[(i + 1) % points.count]
		var p = Sub(a, b)
		var q = Sub(c, b)

		p = p.unitVector()
		q = q.unitVector()

		return Dot(p, q)
	}

	private func squareness(_ points: [OSMPoint]) -> Double {
		var sum = 0.0
		for i in points.indices {
			var dotp = normalizedDotProduct(i, points)
			dotp = filterDotProduct(dotp)
			sum += 2.0 * min(abs(dotp - 1.0), min(abs(dotp), abs(dotp + 1.0)))
		}
		return sum
	}

	func canOrthogonalizeWay(_ way: OsmWay) throws -> EditAction {
		if !way.isClosed() { return try canOrthogonalizeOpenWay(way) }
		if !(way.isWay() != nil) || way.nodes.count < 5 {
			throw EditError.text(NSLocalizedString("Requires a closed way with at least 4 nodes", comment: ""))
		}

#if false
		if squareness(points, count) == 0.0 {
			// already square
			return false
		}
#endif

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Make Rectangular", comment: ""))

			let rectoThreshold = 12.0 // degrees within right or straight to alter
			rectoLowerThreshold = cos((90 - rectoThreshold) * .pi / 180)
			rectoUpperThreshold = cos(rectoThreshold * .pi / 180)

			// For open ways, include all nodes so wrap-around indexing forms a virtual closing edge.
			var points = (isClosed ? Array(way.nodes.dropLast()) : way.nodes).map({
				OSMPoint(x: $0.latLon.lon, y: lat2latp($0.latLon.lat))
			})

			let epsilon = 1e-4

			if points.count == 3 {
				// Pin the two endpoints (0 and 2) and move only the middle vertex (1).
				let corner = 1
				let originalPoint = points[corner]

				for _ in 0..<1000 {
					var tempCorner = corner
					var dotp = 1.0
					let motion = calcMotion(points[corner], corner, points, &tempCorner, &dotp)
					if motion.x.isNaN || motion.y.isNaN || (motion.x == 0 && motion.y == 0) {
						break
					}
					points[corner] = Add(points[corner], motion)
					let score = abs(filterDotProduct(normalizedDotProduct(corner, points)))
					if score < epsilon {
						break
					}
				}

				// apply new position
				if !(points[corner] == originalPoint) {
					let node = way.nodes[corner]
					let latLon = LatLon(x: points[corner].x,
					                    y: latp2lat(points[corner].y))
					setLatLon(latLon, forNode: node)
				}
			} else {
				let originalPoints = points
				var bestScore = 1e9
				var bestPoints: [OSMPoint] = []

				for step in 0..<1000 {
					var tempInt = 0
					var tempDouble = 0.0
					let motions = points.indices.map({
						calcMotion(points[$0], $0, points, &tempInt, &tempDouble)
					})
					for i in points.indices {
						if !motions[i].x.isNaN {
							points[i] = Add(points[i], motions[i])
						}
					}
					let newScore = squareness(points)
					if newScore < bestScore {
						bestPoints = points
						bestScore = newScore
					}
					if bestScore < epsilon {
						print("Straighten steps = \(step)")
						break
					}
				}

				points = bestPoints

				for i in way.nodes.indices {
					let modi = i < points.count ? i : 0
					let node = way.nodes[i]
					if !(points[modi] == originalPoints[modi]) {
						let latLon = LatLon(x: points[modi].x, y: latp2lat(points[modi].y))
						setLatLon(latLon, forNode: node)
					}
				}

				// remove empty nodes on straight sections
				// * deleting nodes that are referenced by non-downloaded ways could case data loss
				for i in points.indices.reversed() {
					if !isClosed, i == 0 || i == points.count - 1 {
						continue
					}
					let node = way.nodes[i]

					if node.wayCount > 1 || node.parentRelations.count > 0 || node.hasInterestingTags() {
						// skip
					} else {
						let dotp = normalizedDotProduct(i, points)
						if dotp < -1 + epsilon {
							if let canDeleteNode = try? canDelete(node, from: way) {
								canDeleteNode()
							} else {
								// oh well...
							}
						}
					}
				}
			}
		}
	}

	// MARK: canMergeNode:intoNode

	// used when dragging a node into another node
	func canMerge(_ node1: OsmNode, into node2: OsmNode) throws -> EditActionReturnNode {
		let survivor: OsmNode
		if node1.ident < 0 {
			survivor = node2
		} else if node2.ident < 0 {
			survivor = node1
		} else if node1.wayCount > node2.wayCount {
			survivor = node1
		} else {
			survivor = node2
		}
		let deadNode = (survivor == node1) ? node2 : node1

		// if the nodes have different relation roles they can't merge

		// 1. disable if the nodes being connected have conflicting relation roles
		let nodes = [survivor, deadNode]
		var restrictions: [OsmRelation] = []
		var seen: [OsmIdentifier: String] = [:]
		for node in nodes {
			for relation in node.parentRelations {
				let member = relation.member(byRef: node)
				let role = member?.role

				// if this node is a via node in a restriction, remember for later
				if relation.isRestriction() {
					restrictions.append(relation)
				}

				if let prevRole = seen[relation.ident],
				   prevRole != role
				{
					throw EditError
						.text(NSLocalizedString("The nodes have conflicting roles in parent relations", comment: ""))
				} else {
					seen[relation.ident] = role
				}
			}
		}

		// gather restrictions for parent ways
		for node in nodes {
			let parents = waysContaining(node)
			for parent in parents {
				for relation in parent.parentRelations {
					if relation.isRestriction() {
						restrictions.append(relation)
					}
				}
			}
		}

		// test restrictions
		for relation in restrictions {
			var memberWays: [OsmWay] = []
			for member in relation.members {
				if member.isWay() {
					guard let memberObj = member.obj as? OsmWay else {
						throw EditError
							.text(NSLocalizedString("A relation the node belongs to is not fully downloaded",
							                        comment: ""))
					}
					memberWays.append(memberObj)
				}
			}

			let f = relation.member(byRole: "from")
			let t = relation.member(byRole: "to")
			let isUturn = f?.ref == t?.ref

			// 2a. disable if connection would damage a restriction (a key node is a node at the junction of ways)
			var collection: [String: Set<OsmNode>] = [:]
			var keyfrom: [OsmNode] = []
			var keyto: [OsmNode] = []
			for member in relation.members {
				let role = member.role ?? ""
				if member.isNode() {
					guard let node = member.obj as? OsmNode else {
						throw EditError
							.text(NSLocalizedString("A relation the node belongs to is not fully downloaded",
							                        comment: ""))
					}
					var c = collection[role] ?? Set<OsmNode>()
					c.insert(node)
					collection[role] = c
					if member.role == "via" {
						keyfrom.append(node)
						keyto.append(node)
					}
				} else if member.isWay() {
					guard let way = member.obj as? OsmWay,
					      way.nodes.count > 0
					else {
						throw EditError
							.text(NSLocalizedString("A relation the node belongs to is not fully downloaded",
							                        comment: ""))
					}
					var c = collection[role] ?? Set<OsmNode>()
					c.formUnion(way.nodes)
					collection[role] = c

					if (member.role == "from") || (member.role == "via") {
						keyfrom.append(way.nodes.first!)
						keyfrom.append(way.nodes.last!)
					}

					if (member.role == "to") || (member.role == "via") {
						keyto.append(way.nodes.first!)
						keyto.append(way.nodes.last!)
					}
				}
			}

			let filter = { node in
				!keyfrom.contains(node) && !keyto.contains(node)
			}
			let from = Array(collection["from"] ?? []).filter(filter)
			let to = Array(collection["to"] ?? []).filter(filter)
			let via = Array(collection["via"] ?? []).filter(filter)

			var connectFrom = false
			var connectVia = false
			var connectTo = false
			var connectKeyFrom = false
			var connectKeyTo = false

			for n in nodes {
				if from.contains(n) {
					connectFrom = true
				}
				if via.contains(n) {
					connectVia = true
				}
				if to.contains(n) {
					connectTo = true
				}
				if keyfrom.contains(n) {
					connectKeyFrom = true
				}
				if keyto.contains(n) {
					connectKeyTo = true
				}
			}
			if (connectFrom && connectTo && !isUturn) || (connectFrom && connectVia) || (connectTo && connectVia) {
				throw EditError.text(NSLocalizedString("Connecting the nodes would damage a relation", comment: ""))
			}

			// connecting to a key node -
			// if both nodes are on a member way (i.e. part of the turn restriction),
			// the connecting node must be adjacent to the key node.
			if connectKeyFrom || connectKeyTo {
				var n0: OsmNode?
				var n1: OsmNode?
				for way in memberWays {
					if way.nodes.contains(nodes[0]) {
						n0 = nodes[0]
					}
					if way.nodes.contains(nodes[1]) {
						n1 = nodes[1]
					}
				}

				if n0 != nil, n1 != nil {
					// both nodes are part of the restriction
					throw EditError.text(NSLocalizedString("Connecting the nodes would damage a relation", comment: ""))
				}
			}
		}

		let finishMerge: ([String: String]) -> OsmNode = { [self] resolvedTags in
			if survivor == node1 {
				// update survivor to have location of other node
				setLatLon(node2.latLon, forNode: survivor)
			}

			setTags(resolvedTags, for: survivor)

			// need to replace the node in all objects everywhere
			for (_, way) in ways {
				while let index = way.nodes.firstIndex(of: deadNode) {
					addNodeUnsafe(survivor, to: way, at: index)
					deleteNodeUnsafe(inWay: way, index: index + 1, preserveNode: false)
				}
			}

			for (_, relation) in relations {
				while let index = relation.members.firstIndex(where: { $0.obj == deadNode }) {
					let member = relation.members[index]
					let newMember = OsmMember(obj: survivor, role: member.role)
					addMemberUnsafe(newMember, to: relation, at: index + 1)
					deleteMember(inRelationUnsafe: relation, index: index, deletingRelationIfEmpty: true)
				}
			}
			deleteNodeUnsafe(deadNode)
			return survivor
		}

		// Check for tag conflicts after structural validation passes
		switch OsmTags.mergeTags(current: survivor.tags, incoming: deadNode.tags) {
		case .identical:
			return { finishMerge(survivor.tags) }
		case let .trivial(mergedTags):
			return { finishMerge(mergedTags) }
		case .merged, .conflicted:
			throw EditError.tagConflict(current: survivor.tags,
			                            incoming: deadNode.tags,
			                            finishMerge: finishMerge)
		}
	}

	// MARK: canStraightenWay

	private func positionAlongWay(_ node: OSMPoint, _ start: OSMPoint, _ end: OSMPoint) -> Double {
		return ((node.x - start.x) * (end.x - start.x) + (node.y - start.y) * (end.y - start.y)) /
			MagSquared(Sub(end, start))
	}

	func canStraightenWay(_ way: OsmWay) throws -> EditAction {
		let count = way.nodes.count
		var points: [OSMPoint?] = way.nodes.map({ OSMPoint(x: $0.latLon.lon, y: lat2latp($0.latLon.lat)) })
		if count > 2 {
			let startPoint = points[0]!
			let endPoint = points[count - 1]!
			let threshold = 0.2 * startPoint.distanceToPoint(endPoint)
			for i in 1..<(count - 1) {
				let node = way.nodes[i]
				let point = points[i]!
				let u = positionAlongWay(point, startPoint, endPoint)
				let newPoint = Add(startPoint, Mult(Sub(endPoint, startPoint), u))

				let dist = newPoint.distanceToPoint(point)
				if dist > threshold {
					throw EditError.text(NSLocalizedString("The way is not sufficiently straight", comment: ""))
				}

				// if node is interesting then move it, otherwise delete it.
				if node.wayCount > 1 || node.parentRelations.count > 0 || node.hasInterestingTags() {
					points[i] = newPoint
				} else {
					// safe to delete
					points[i] = nil
				}
			}
		}

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Straighten", comment: ""))

			var i = count - 1
			while i >= 0 {
				if let point = points[i] {
					// update position
					let node = way.nodes[i]
					let latLon = LatLon(x: point.x,
					                    y: latp2lat(point.y))
					setLatLon(latLon, forNode: node)
				} else {
					// remove point
					let node = way.nodes[i]
					if let canDelete = try? self.canDelete(node, from: way) {
						canDelete()
					} else {
						// no big deal
					}
				}
				i -= 1
			}
		}
	}

	// MARK: canReverse

	static func reverseKey(_ key: String) -> String {
		// Some keys should never be reversed (e.g. red_turn:right)
		if key.hasPrefix("red_turn:right") || key.hasPrefix("red_turn:left") {
			return key
		}
		// Try infix replacements first (e.g. cycleway:right:surface)
		let infixReplacements: [(String, String)] = [
			(":right:", ":left:"),
			(":left:", ":right:"),
			(":forward:", ":backward:"),
			(":backward:", ":forward:")
		]
		for (old, new) in infixReplacements {
			if key.contains(old) {
				return key.replacingOccurrences(of: old, with: new)
			}
		}
		// Then try suffix replacements (e.g. cycleway:right)
		let suffixReplacements: [(String, String)] = [
			(":right", ":left"),
			(":left", ":right"),
			(":forward", ":backward"),
			(":backward", ":forward")
		]
		for (old, new) in suffixReplacements {
			if key.hasSuffix(old) {
				return String(key.dropLast(old.count)) + new
			}
		}
		return key
	}

	private static func isNumeric(_ s: String) -> Bool {
		return Double(s) != nil
	}

	/// Check if a key component matches any of the descriptive tag names whose
	/// values should not be reversed (e.g. name, description, source, etc.)
	private static func isDescriptiveKey(_ key: String) -> Bool {
		let descriptiveWords = ["description", "name", "note", "website", "ref",
		                        "source", "comment", "watch", "attribution"]
		// Split by : and _ to get key components, matching iD's
		// /(^|_|:)(description|name|...)(_|:|$)/ regex
		let components = key.components(separatedBy: CharacterSet(charactersIn: ":_"))
		return components.contains(where: { descriptiveWords.contains($0) })
	}

	static func reverseValue(_ key: String, _ value: String, allTags: [String: String]) -> String {
		// Keys whose values should not be reversed
		if isDescriptiveKey(key) {
			return value
		}
		if key.hasPrefix("turn:") {
			return value
		}
		if key == "driving_side" {
			return value
		}
		if key == "side" && allTags["highway"] == "cyclist_waiting_aid" {
			return value
		}
		if key == "railway:turnout_side" {
			return value
		}

		// Negate numeric incline values
		if key == "incline" && isNumeric(value) {
			let ch = value[value.startIndex]
			if ch == "-" {
				return String(value.dropFirst())
			} else if ch == "+" {
				return "-\(value.dropFirst())"
			} else {
				return "-\(value)"
			}
		}

		// General value replacements
		let valueReplacements = [
			"left": "right",
			"right": "left",
			"up": "down",
			"down": "up",
			"forward": "backward",
			"backward": "forward",
			"forwards": "backward",
			"backwards": "forward"
		]
		return valueReplacements[value] ?? value
	}

	func canReverse(_ way: OsmWay) throws -> EditAction {
		let roleReversals = [
			"forward": "backward",
			"backward": "forward",
			"forwards": "backward",
			"backwards": "forward"
		]

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Reverse", comment: ""))

			// reverse nodes
			let newNodes = Array(way.nodes.reversed())
			for i in 0..<newNodes.count {
				addNodeUnsafe(newNodes[i], to: way, at: i)
			}

			while way.nodes.count > newNodes.count {
				deleteNodeUnsafe(inWay: way, index: way.nodes.count - 1, preserveNode: false)
			}

			// reverse tags on way
			var newWayTags: [String: String] = [:]
			for (key, value) in way.tags {
				let k = Self.reverseKey(key)
				let v = Self.reverseValue(key, value, allTags: way.tags)
				newWayTags[k] = v
			}
			setTags(newWayTags, for: way)

			// reverse tags on nodes in way
			for node in way.nodes {
				guard !node.tags.isEmpty else { continue }
				var newNodeTags: [String: String] = [:]
				for (key, value) in node.tags {
					let k = Self.reverseKey(key)
					let v = Self.reverseValue(key, value, allTags: node.tags)
					newNodeTags[k] = v
				}
				if newNodeTags != node.tags {
					setTags(newNodeTags, for: node)
				}
			}

			// reverse roles in relations the way belongs to
			for relation in way.parentRelations {
				for member in relation.members {
					if member.obj == way,
					   let role = member.role,
					   let newRole = roleReversals[role],
					   let index = relation.members.firstIndex(of: member)
					{
						let newMember = OsmMember(obj: way, role: newRole)
						deleteMember(inRelationUnsafe: relation, index: index, deletingRelationIfEmpty: false)
						addMemberUnsafe(newMember, to: relation, at: index)
					}
				}
			}
		}
	}

	// MARK: deleteNodeFromWay

	func canDisconnectOrDelete(_ node: OsmNode, in way: OsmWay, isDelete: Bool) throws {
		// only care if node is an endpoiont
		if node == way.nodes.first || node == way.nodes.last {
			// we don't want to truncate a way that is a portion of a route relation, polygon, etc.
			for relation in way.parentRelations {
				if relation.isRestriction() {
					for member in relation.members {
						if member.obj == nil {
							throw EditError.text(NSLocalizedString(
								"The way belongs to a relation that is not fully downloaded",
								comment: ""))
						}
					}

					// only permissible if deleting interior node of via, or non-via node in from/to
					let viaList = relation.members(byRole: "via")
					let from = relation.member(byRole: "from")
					let to = relation.member(byRole: "to")
					if from?.obj == way || to?.obj == way {
						if isDelete, way.nodes.count <= 2 {
							// deleting node will cause degenerate way
							throw EditError
								.text(NSLocalizedString("Can't remove Turn Restriction to/from way", comment: ""))
						}
						for viaMember in viaList {
							if viaMember.obj == node {
								throw EditError
									.text(NSLocalizedString("Can't remove Turn Restriction 'via' node", comment: ""))
							} else {
								if let viaObject = viaMember.obj,
								   let common = viaObject.isWay()?.connectsTo(way: way)
								{
									if common.isNode() == node {
										// deleting the node that connects from/to and via
										throw EditError.text(NSLocalizedString(
											"Can't remove Turn Restriction node connecting 'to'/'from' to 'via'",
											comment: ""))
									}
								}
							}
						}
					}

					// disallow deleting an endpoint of any via way, or a via node itself
					for viaMember in viaList {
						if viaMember.obj == way {
							// can't delete an endpoint of a via way
							throw EditError
								.text(NSLocalizedString("Can't remove node in Turn Restriction 'via' way", comment: ""))
						}
					}
				} else if relation.isMultipolygon() {
					// okay
				} else {
					// don't allow deleting an endpoint node of routes, etc.
					throw EditError
						.text(NSLocalizedString("Can't remove component of a Route or similar relation", comment: ""))
				}
			}
		}
	}

	func canDelete(_ node: OsmNode, from way: OsmWay) throws -> EditAction {
		try canDisconnectOrDelete(node, in: way, isDelete: true)
		return { [self] in
			let needAreaFixup = way.nodes.last == node && way.nodes.first == node
			while let index = way.nodes.firstIndex(of: node) {
				deleteNodeUnsafe(inWay: way, index: index, preserveNode: false)
			}
			if way.nodes.count < 2 {
				if let delete = try? canDelete(way) {
					delete() // this will also delete any relations the way belongs to
				} else {
					deleteWayUnsafe(way)
				}
			} else if needAreaFixup {
				// special case where deleted node is first & last node of an area
				addNodeUnsafe(way.nodes.first!, to: way, at: way.nodes.count)
			}
			updateParentMultipolygonRelationRoles(for: way)
		}
	}

	// MARK: canDisconnectWay

	// disconnect all other ways from the selected way joined to it at node
	// if the node doesn't belong to any other ways then it's a self-intersection
	func canDisconnectWay(_ way: OsmWay, at node: OsmNode) throws -> EditActionReturnNode {
		if !way.nodes.contains(node) {
			throw EditError.text(NSLocalizedString("Node is not an element of way", comment: ""))
		}
		if node.wayCount < 2 {
			throw EditError.text(NSLocalizedString("The way must have at least 2 nodes", comment: ""))
		}

		try canDisconnectOrDelete(node, in: way, isDelete: false)

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Disconnect", comment: ""))

			let loc = node.latLon
			let newNode = createNode(atLocation: loc)
			setTags(node.tags, for: newNode)

			if waysContaining(node).count > 1 {
				// detach node from other ways containing it
				while let index = way.nodes.firstIndex(of: node) {
					addNodeUnsafe(newNode, to: way, at: index + 1)
					deleteNodeUnsafe(inWay: way, index: index, preserveNode: false)
				}
			} else {
				// detach node from self-intersection
				if let index = way.nodes.firstIndex(of: node) {
					addNodeUnsafe(newNode, to: way, at: index + 1)
					deleteNodeUnsafe(inWay: way, index: index, preserveNode: false)
				}
			}
			return newNode
		}
	}

	// MARK: canExtractNode

	func canExtractNode(_ node: OsmNode) throws -> EditAction {
		return { [self] in
			registerUndoCommentString(NSLocalizedString("Extract Node",
			                                            comment: "Edit action"))
			let newNode = createNode(atLocation: node.latLon)
			for way in waysContaining(node) {
				while let index = way.nodes.firstIndex(of: node) {
					undoManager.apply(.addNode(way, newNode, index: index + 1))
					undoManager.apply(.removeNode(way, index: index))
				}
			}
		}
	}

	// MARK: canSplitWay

	// if the way is closed, we need to search for a partner node
	// to split the way at.
	//
	// The following looks for a node that is both far away from
	// the initial node in terms of way segment length and nearby
	// in terms of beeline-distance. This assures that areas get
	// split on the most "natural" points (independent of the number
	// of nodes).
	// For example: bone-shaped areas get split across their waist
	// line, circles across the diameter.
	private func splitArea(_ nodes: [OsmNode], _ idxA: Int) -> Int {
		let count = nodes.count
		var lengths = [Double](repeating: 0.0, count: count)
		var best: Double = 0
		var idxB = 0

		assert(idxA >= 0 && idxA < count)

		// calculate lengths
		var length: Double = 0
		var i = (idxA + 1) % count
		while i != idxA {
			let n1 = nodes[i]
			let n2 = nodes[(i - 1 + count) % count]
			length += n1.location().distanceToPoint(n2.location())
			lengths[i] = length
			i = (i + 1) % count
		}
		lengths[idxA] = 0.0 // never used, but need it to convince static analyzer that it isn't an unitialized variable
		length = 0
		i = (idxA - 1 + count) % count
		while i != idxA {
			let n1 = nodes[i]
			let n2 = nodes[(i + 1) % count]
			length += n1.location().distanceToPoint(n2.location())
			if length < lengths[i] {
				lengths[i] = length
			}
			i = (i - 1 + count) % count
		}

		// determine best opposite node to split
		for i in 0..<count {
			if i == idxA {
				continue
			}
			let n1 = nodes[idxA]
			let n2 = nodes[i]
			let cost = lengths[i] / n1.location().distanceToPoint(n2.location())
			if cost > best {
				idxB = i
				best = cost
			}
		}

		return idxB
	}

	// returns the new other half
	func canSplitWay(_ selectedWay: OsmWay, at node: OsmNode) throws -> EditActionReturnWay {
		return { [self] in
			registerUndoCommentString(NSLocalizedString("Split", comment: ""))
			let wayA = selectedWay
			let wayB = createWay()
			setTags(wayA.tags, for: wayB)

			let wayIsOuter = (wayA.isSimpleMultipolygonOuterMember()
				? wayA.parentRelations.last : nil) // only 1 parent relation if it is simple

			if wayA.isClosed() {
				// remove duplicated node
				deleteNodeUnsafe(inWay: wayA, index: wayA.nodes.count - 1, preserveNode: false)

				// get segment indices
				let idxA = wayA.nodes.firstIndex(of: node)!
				let idxB = splitArea(wayA.nodes, idxA)

				// build new way
				var i = idxB
				while i != idxA {
					addNodeUnsafe(wayA.nodes[i], to: wayB, at: wayB.nodes.count)
					i = (i + 1) % wayA.nodes.count
				}

				// delete moved nodes from original way
				for n in wayB.nodes {
					let i = wayA.nodes.firstIndex(of: n)!
					deleteNodeUnsafe(inWay: wayA, index: i, preserveNode: false)
				}

				// rebase A so it starts with selected node
				while wayA.nodes.first != node {
					addNodeUnsafe(wayA.nodes.first!, to: wayA, at: wayA.nodes.count)
					deleteNodeUnsafe(inWay: wayA, index: 0, preserveNode: false)
				}

				// add shared endpoints
				addNodeUnsafe(wayB.nodes.first!, to: wayA, at: wayA.nodes.count)
				addNodeUnsafe(wayA.nodes.first!, to: wayB, at: wayB.nodes.count)
			} else {
				// place common node in new way
				addNodeUnsafe(node, to: wayB, at: 0)

				// move remaining nodes to 2nd way
				let idx = wayA.nodes.firstIndex(of: node)! + 1
				while idx < wayA.nodes.count {
					addNodeUnsafe(wayA.nodes[idx], to: wayB, at: wayB.nodes.count)
					deleteNodeUnsafe(inWay: wayA, index: idx, preserveNode: false)
				}
			}

			// get a unique set of parent relations (de-duplicate)
			let relations = Set<OsmRelation>(wayA.parentRelations)

			// fix parent relations
			for relation in relations {
				if relation.isRestriction() {
					let f = relation.member(byRole: "from")
					let v = relation.members(byRole: "via")
					let t = relation.member(byRole: "to")

					if f?.obj == wayA || t?.obj == wayA {
						// 1. split a FROM/TO
						var keepB = false
						for member in v {
							guard let via = member.obj else {
								continue
							}
							if let isNode = via.isNode() {
								if wayB.nodes.contains(isNode) {
									keepB = true
									break
								} else if via.isWay() != nil, (via.isWay()?.connectsTo(way: wayB)) != nil {
									keepB = true
									break
								}
							}
						}

						if keepB {
							// replace member(s) referencing A with B
							for index in 0..<relation.members.count {
								let memberA = relation.members[index]
								if memberA.obj == wayA {
									let memberB = OsmMember(obj: wayB, role: memberA.role)
									addMemberUnsafe(memberB, to: relation, at: index + 1)
									deleteMember(
										inRelationUnsafe: relation,
										index: index,
										deletingRelationIfEmpty: false)
								}
							}
						}
					} else {
						// 2. split a VIA
						var prevWay = f?.obj
						for index in 0..<relation.members.count {
							let memberA = relation.members[index]
							if memberA.role == "via" {
								if memberA.obj == wayA {
									let memberB = OsmMember(obj: wayB, role: memberA.role)
									if let prevWay = prevWay as? OsmWay {
										let insertBefore = (wayB.connectsTo(way: prevWay) != nil) && true
										addMemberUnsafe(memberB, to: relation, at: insertBefore ? index : index + 1)
										break
									}
								}
								prevWay = memberA.obj
							}
						}
					}
				} else {
					// All other relations (Routes, Multipolygons, etc):
					// 1. Both `wayA` and `wayB` remain in the relation
					// 2. But must be inserted as a pair
					if relation == wayIsOuter {
						let merged = relation.tags.merging(wayA.tags) { _, incoming in incoming }
						setTags(merged, for: relation)
						setTags([:], for: wayA)
						setTags([:], for: wayB)
					}

					// if this is a route relation we want to add the new member in such a way that the route maintains a consecutive sequence of ways
					var prevWay: OsmWay?
					var index = 0
					for member in relation.members {
						if member.obj == wayA {
							let insertBefore = (prevWay != nil) && ((prevWay?.isWay()?.connectsTo(way: wayB)) != nil)
							let newMember = OsmMember(obj: wayB, role: member.role)
							addMemberUnsafe(newMember, to: relation, at: insertBefore ? index : index + 1)
							break
						}
						prevWay = member.obj as? OsmWay
						index += 1
					}
				}
			}

			return wayB
		}
	}

	// MARK: Turn-restriction relations

	func updateTurnRestrictionRelation(_ restriction: OsmRelation?, via viaNode: OsmNode,
	                                   from fromWay: OsmWay, fromWayNode: OsmNode,
	                                   to toWay: OsmWay, toWayNode: OsmNode,
	                                   turn strTurn: String,
	                                   newWays resultWays: inout [OsmWay],
	                                   willSplit requiresSplitting: ((_ splitWays: [OsmWay]) -> Bool)?) -> OsmRelation?
	{
		if !fromWay.nodes.contains(viaNode) ||
			!fromWay.nodes.contains(fromWayNode) ||
			!toWay.nodes.contains(viaNode) ||
			!toWay.nodes.contains(toWayNode) ||
			viaNode == fromWayNode ||
			viaNode == toWayNode
		{
			// error
			return nil
		}

		// find ways that need to be split
		var splits: [OsmWay] = []
		let list = (fromWay == toWay) ? [fromWay] : [fromWay, toWay]
		for way in list {
			var split = false
			if way.isClosed() {
				split = true
			} else if way.nodes.first != viaNode, way.nodes.last != viaNode {
				split = true
			}
			if split {
				splits.append(way)
			}
		}
		if let requiresSplitting = requiresSplitting,
		   splits.count > 0,
		   !requiresSplitting(splits)
		{
			return nil
		}

		// get all necessary splits
		var splitFuncs: [EditActionReturnWay] = []
		for way in splits {
			guard let split = try? canSplitWay(way, at: viaNode) else {
				return nil
			}
			splitFuncs.append(split)
		}

		registerUndoCommentString(NSLocalizedString("create turn restriction", comment: ""))

		var fromWay = fromWay
		var toWay = toWay

		var newWays: [OsmWay] = []
		for i in splitFuncs.indices {
			let way = splits[i]
			let newWay = splitFuncs[i]()
			if way == fromWay, newWay.nodes.contains(fromWayNode) {
				fromWay = newWay
			}
			if way == toWay, newWay.nodes.contains(toWayNode) {
				toWay = newWay
			}
			newWays.append(newWay)
		}
		AppDelegate.shared.mapView.mapData.consistencyCheck()

		var restriction = restriction
		if restriction == nil {
			restriction = createRelation()
		} else {
			while restriction!.members.count > 0 {
				deleteMember(inRelationUnsafe: restriction!, index: 0, deletingRelationIfEmpty: false)
				AppDelegate.shared.mapView.mapData.consistencyCheck()
			}
		}

		var tags: [String: String] = [:]
		tags["type"] = "restriction"
		tags["restriction"] = strTurn
		setTags(tags, for: restriction!)

		let fromM = OsmMember(obj: fromWay, role: "from")
		let viaM = OsmMember(obj: viaNode, role: "via")
		let toM = OsmMember(obj: toWay, role: "to")

		addMemberUnsafe(fromM, to: restriction!, at: 0)
		AppDelegate.shared.mapView.mapData.consistencyCheck()
		addMemberUnsafe(viaM, to: restriction!, at: 1)
		AppDelegate.shared.mapView.mapData.consistencyCheck()
		addMemberUnsafe(toM, to: restriction!, at: 2)

		AppDelegate.shared.mapView.mapData.consistencyCheck()

		resultWays = newWays

		return restriction
	}

	// MARK: joinWay

	// Join two ways together, returning the new way (which is the older of the two)
	func canJoin(_ selectedWay: OsmWay, at selectedNode: OsmNode) throws -> EditActionReturnWay {
		if selectedWay.nodes.first != selectedNode, selectedWay.nodes.last != selectedNode {
			throw EditError.text(NSLocalizedString("Node must be the first or last node of the way", comment: ""))
		}

		let ways = waysContaining(selectedNode)
		var otherWays: [OsmWay] = []
		var otherMatchingTags: [OsmWay] = []
		for way in ways {
			if way == selectedWay {
				continue
			}
			if way.nodes.first == selectedNode || way.nodes.last == selectedNode {
				if way.tags == selectedWay.tags {
					otherMatchingTags.append(way)
				} else {
					otherWays.append(way)
				}
			}
		}
		if otherMatchingTags.count != 0 {
			otherWays = otherMatchingTags
		}
		if otherWays.count > 1 {
			// ambigious connection
			throw EditError.text(NSLocalizedString("The target way is ambiguous", comment: ""))
		} else if otherWays.count == 0 {
			throw EditError.text(NSLocalizedString("Missing way to connect to", comment: ""))
		}
		var otherWay = otherWays.first!
		if (otherWay.nodes.count + selectedWay.nodes.count) > 2000 {
			throw EditError.text(NSLocalizedString("Max nodes after joining is 2000", comment: ""))
		}

		var relations = Set<OsmRelation>(selectedWay.parentRelations)
		relations = relations.intersection(Set<OsmRelation>(otherWay.parentRelations))
		for relation in relations {
			// both belong to relation
			if relation.isRestriction() {
				// joining is only okay if both belong to via
				let viaList = relation.members(byRole: "via")
				var foundSet = 0
				for member in viaList {
					if member.obj == selectedWay {
						foundSet |= 1
					}
					if member.obj == otherWay {
						foundSet |= 2
					}
				}
				if foundSet != 3 {
					throw EditError.text(NSLocalizedString(
						"Joining would invalidate a Turn Restriction the way belongs to",
						comment: ""))
				}
			}
			// route or polygon, so should be okay
		}

		// check if extending the way would break something
		var loc = selectedWay.nodes.firstIndex(of: selectedNode) ?? 0
		_ = try canAddNode(to: selectedWay, at: loc > 0 ? loc : loc + 1)

		loc = otherWay.nodes.firstIndex(of: selectedNode) ?? 0
		_ = try canAddNode(to: otherWay, at: loc > 0 ? loc : loc + 1)

		let newTags: [String: String]
		switch OsmTags.mergeTags(current: selectedWay.tags, incoming: otherWay.tags) {
		case .identical:
			newTags = selectedWay.tags
		case let .trivial(merged), let .merged(merged):
			newTags = merged
		case .conflicted:
			throw EditError.text(NSLocalizedString("The ways contain incompatible tags", comment: ""))
		}

		// preserve the older of the two ways
		var selectedWay = selectedWay
		if selectedWay.version < otherWay.version || (selectedWay.ident < 0 && otherWay.ident > 0) {
			swap(&selectedWay, &otherWay)
		}

		return { [self] in

			// join nodes, preserving selected way
			if selectedWay.nodes.last == otherWay.nodes[0] {
				registerUndoCommentString(NSLocalizedString("Join", comment: ""))
				for n in otherWay.nodes.dropFirst() {
					addNodeUnsafe(n, to: selectedWay, at: selectedWay.nodes.count)
				}
			} else if selectedWay.nodes.last == otherWay.nodes.last {
				registerUndoCommentString(NSLocalizedString("Join", comment: ""))
				let reverse = try! canReverse(otherWay) // reverse the tags on other way
				reverse()
				for n in otherWay.nodes.dropFirst() {
					addNodeUnsafe(n, to: selectedWay, at: selectedWay.nodes.count)
				}
			} else if selectedWay.nodes[0] == otherWay.nodes[0] {
				registerUndoCommentString(NSLocalizedString("Join", comment: ""))
				let reverse = try! canReverse(otherWay) // reverse the tags on other way
				reverse()
				for n in otherWay.nodes.reversed().dropFirst() {
					addNodeUnsafe(n, to: selectedWay, at: 0)
				}
			} else if selectedWay.nodes[0] == otherWay.nodes.last {
				registerUndoCommentString(NSLocalizedString("Join", comment: ""))
				for n in otherWay.nodes.reversed().dropFirst() {
					addNodeUnsafe(n, to: selectedWay, at: 0)
				}
			} else {
				fatalError()
			}

			// join tags
			setTags(newTags, for: selectedWay)

			deleteWayUnsafe(otherWay)
			updateParentMultipolygonRelationRoles(for: selectedWay)

			// return the new combined way
			return selectedWay
		}
	}

	// MARK: canCloseWay

	/// Returns an action that closes `way` by appending the nodes in `pathNodes`
	/// to the way.
	///
	/// `pathNodes` is the full closing path as returned by `CloseAreaHelper`, i.e.
	/// `pathNodes.first === way.nodes.last` and
	/// `pathNodes.last === way.nodes.first`.  The first element is skipped (it
	/// is already the last node of the way) and the remaining nodes are
	/// appended, which makes `way` closed.
	func canCloseWay(_ way: OsmWay, withPath pathNodes: [OsmNode]) throws -> EditAction {
		guard pathNodes.count >= 2,
		      pathNodes.first === way.nodes.last,
		      pathNodes.last === way.nodes.first
		else {
			throw EditError.text(NSLocalizedString("Invalid closing path", comment: ""))
		}
		let nodesToAdd = Array(pathNodes.dropFirst()) // skip the already-present last node
		if way.nodes.count + nodesToAdd.count > 2000 {
			throw EditError.text(NSLocalizedString("Maximum way length is 2000 nodes", comment: ""))
		}
		return { [self] in
			registerUndoCommentString(NSLocalizedString("Close Area", comment: ""))
			for node in nodesToAdd {
				addNodeUnsafe(node, to: way, at: way.nodes.count)
			}
			updateParentMultipolygonRelationRoles(for: way)
		}
	}

	// MARK: canCircularizeWay

	// The closing reference counts toward the 2,000-node way limit.
	private var maximumCircularWayVertices: Int { return 1999 }

	private func geometryDistance(_ a: LatLon, _ b: LatLon) -> Double {
		guard validGeometryLocation(a), validGeometryLocation(b) else { return .nan }
		return CLLocation(latitude: a.lat, longitude: a.lon)
			.distance(from: CLLocation(latitude: b.lat, longitude: b.lon))
	}

	private func circularRadiusInMeters(_ center: OSMPoint, _ radius: Double) -> Double {
		return geometryDistance(geometryLocation(center),
		                        geometryLocation(OSMPoint(x: center.x, y: center.y + radius)))
	}

	private func automaticCircleCount(_ radiusMeters: Double) -> Int {
		// JOSM's density: 6 * sqrt(radius in metres), rounded up to an even count.
		let even = 2.0 * ceil(3.0 * sqrt(radiusMeters) - 1e-8)
		return min(maximumCircularWayVertices, max(6, Int(min(even, Double(maximumCircularWayVertices)))))
	}

	private struct ExistingCircle {
		let center: OSMPoint
		let radius: Double
		let angles: [Double]
		let advances: [Double]
		let direction: Double
	}

	private func existingCircle(_ nodes: [OsmNode]) -> ExistingCircle? {
		// Treat triangles, rectangles and other very sparse outlines as inputs
		// to the original tool, not as circles awaiting refinement.
		guard nodes.count >= 6 else { return nil }
		let origin = geometryPoint(nodes[0].latLon)
		let points = nodes.map { Sub(geometryPoint($0.latLon), origin) }
		// A well-separated triple defines the circle even with uneven sampling.
		// Work relative to the first point to avoid loss of precision at small radii.
		guard let a = points.max(by: { Dot($0, $0) < Dot($1, $1) }),
		      let b = points.max(by: { abs(geometryCross(a, $0)) < abs(geometryCross(a, $1)) })
		else { return nil }
		let aa = Dot(a, a)
		let bb = Dot(b, b)
		let d = 2.0 * geometryCross(a, b)
		guard aa.isFinite, aa > 0, d.isFinite, abs(d) > aa * 1e-6 else { return nil }
		let localCenter = OSMPoint(x: (aa * b.y - bb * a.y) / d,
		                           y: (a.x * bb - b.x * aa) / d)
		let radius = hypot(localCenter.x, localCenter.y)
		guard radius.isFinite, radius > 0 else { return nil }
		let spokes = points.map { Sub($0, localCenter) }
		guard spokes.allSatisfy({ abs(hypot($0.x, $0.y) - radius) <= radius * 0.01 }) else { return nil }
		let sweeps = spokes.indices.map { i -> Double in
			let a = spokes[i]
			let b = spokes[(i + 1) % spokes.count]
			return atan2(geometryCross(a, b), Dot(a, b))
		}
		let total = sweeps.reduce(0.0, +)
		let dir = total > 0 ? 1.0 : -1.0
		let advances = sweeps.map { $0 * dir }
		guard abs(abs(total) - 2.0 * Double.pi) < 1e-6,
		      advances.allSatisfy({ $0 > 1e-9 && $0 < Double.pi - 1e-9 })
		else { return nil }
		return ExistingCircle(center: Add(origin, localCenter), radius: radius,
		                      angles: spokes.map { atan2($0.y, $0.x) }, advances: advances, direction: dir)
	}

	func canCircularizeWayAutomatically(_ way: OsmWay) throws -> EditAction {
		guard way.isClosed(), way.nodes.count >= 4 else {
			throw EditError.text(NSLocalizedString("Requires a closed way with at least 3 nodes", comment: ""))
		}
		let nodes = Array(way.nodes.dropLast())
		guard nodes.count <= maximumCircularWayVertices else { return {} }
		guard let circle = existingCircle(nodes) else {
			// Retain the original fitting and slot placement on the first pass;
			// change only the automatically chosen count, never thinning a way.
			var center = way.centerPoint()
			center.lat = lat2latp(center.lat)
			let radius = AverageDistanceToCenter(way, center)
			let meters = circularRadiusInMeters(OSMPoint(x: center.lon, y: center.lat), radius)
			guard meters.isFinite, meters > 0 else { return {} }
			return try canCircularizeWay(way, nodeCount: max(nodes.count, automaticCircleCount(meters)))
		}

		let meters = circularRadiusInMeters(circle.center, circle.radius)
		guard meters.isFinite, meters > 0 else { return {} }
		let radiusCeiling = Int(min(Double(maximumCircularWayVertices), floor(24.0 * sqrt(meters) + 1e-8)))
		let ceiling = max(automaticCircleCount(meters), radiusCeiling)
		let budget = min(nodes.count, ceiling - nodes.count)
		guard budget > 0 else { return {} }
		return addCircularDetail(to: way, nodes: nodes, circle: circle, budget: budget)
	}

	private func addCircularDetail(to way: OsmWay, nodes: [OsmNode], circle: ExistingCircle,
	                               budget: Int) -> EditAction
	{
		let count = nodes.count
		let original = nodes.map(\.latLon)
		let minimumSpacing = 0.25 // metres; leave closely spaced geometry alone
		func spaced(_ a: LatLon, _ b: LatLon) -> Bool {
			return geometryDistance(a, b) >= minimumSpacing
		}
		func atAngle(_ angle: Double) -> LatLon {
			return geometryLocation(OSMPoint(x: circle.center.x + cos(angle) * circle.radius,
			                                 y: circle.center.y + sin(angle) * circle.radius))
		}
		func isSharedEdge(_ i: Int) -> Bool {
			let a = nodes[i]
			let b = nodes[(i + 1) % count]
			guard a.wayCount > 1, b.wayCount > 1 else { return false }
			return waysContaining(a).contains { other in
				guard other !== way else { return false }
				return zip(other.nodes, other.nodes.dropFirst()).contains { edge in
					return (edge.0 === a && edge.1 === b) || (edge.0 === b && edge.1 === a)
				}
			}
		}

		let widestFirst = nodes.indices.sorted { a, b in
			let x = circle.advances[a]
			let y = circle.advances[b]
			return x == y ? a < b : x > y
		}
		var inserts: [Int: LatLon] = [:]
		for i in widestFirst {
			if inserts.count == budget { break }
			let mid = atAngle(circle.angles[i] + circle.direction * circle.advances[i] / 2.0)
			if spaced(original[i], mid), spaced(mid, original[(i + 1) % count]), !isSharedEdge(i) {
				inserts[i] = mid
			}
		}
		guard !inserts.isEmpty else { return {} }

		var anchors = nodes.indices.filter { keepsGeometryPosition(nodes[$0], in: way) }
		if anchors.isEmpty { anchors = [0] } // keep the original phase if there are no anchors
		var moves: [Int: LatLon] = [:]
		for (ordinal, start) in anchors.enumerated() {
			let nextAnchor = anchors[(ordinal + 1) % anchors.count]
			let end = nextAnchor > start ? nextAnchor : nextAnchor + count
			let edges = (start..<end).map { $0 % count }
			let span = edges.reduce(0.0) { $0 + circle.advances[$1] }
			let added = edges.filter { inserts[$0] != nil }.count
			let mean = span / Double(edges.count)
			// In an evenly spaced arc even a partial fill must not move old nodes.
			guard added > 0, edges.contains(where: { abs(circle.advances[$0] - mean) > mean * 0.01 }) else { continue }
			let step = circle.direction * span / Double(edges.count + added)
			var slot = 1
			var previous = original[start]
			var arcMoves: [Int: LatLon] = [:]
			var arcInserts: [Int: LatLon] = [:]
			var safeSpacing = true
			for (offset, i) in edges.enumerated() {
				if inserts[i] != nil {
					let loc = atAngle(circle.angles[start] + Double(slot) * step)
					safeSpacing = safeSpacing && spaced(previous, loc)
					previous = loc
					arcInserts[i] = loc
					slot += 1
				}
				if offset + 1 < edges.count {
					let loc = atAngle(circle.angles[start] + Double(slot) * step)
					safeSpacing = safeSpacing && spaced(previous, loc)
					previous = loc
					arcMoves[(i + 1) % count] = loc
					slot += 1
				}
			}
			// If equal spacing would crowd nodes, keep the eligible midpoints
			// from the original plan and don't move existing nodes on this arc.
			if safeSpacing, spaced(previous, original[nextAnchor]) {
				for (i, loc) in arcMoves { moves[i] = loc }
				for (i, loc) in arcInserts { inserts[i] = loc }
			}
		}

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Add Detail to Circle", comment: "Edit action"))
			for i in moves.keys.sorted() {
				if let loc = moves[i], loc.lat != original[i].lat || loc.lon != original[i].lon {
					setLatLon(loc, forNode: nodes[i])
				}
			}
			for i in inserts.keys.sorted(by: >) {
				if let loc = inserts[i] {
					addNodeUnsafe(createNode(atLocation: loc), to: way, at: i + 1)
				}
			}
		}
	}

	private func AverageDistanceToCenter(_ way: OsmWay, _ center: LatLon) -> Double {
		var d: Double = 0
		for i in 0..<(way.nodes.count - 1) {
			let n = way.nodes[i]
			d += hypot(n.latLon.lon - center.lon,
			           lat2latp(n.latLon.lat) - center.lat)
		}
		return (center, radius)
	}

	/// Intersects the ray from `origin` through `target` with the circle `(center, radius)`,
	/// returning the forward intersection point closest to `target`.
	private static func intersectRayWithCircle(
		from origin: OSMPoint,
		through target: OSMPoint,
		center: OSMPoint,
		radius: Double
	) -> OSMPoint? {
		let dx = target.x - origin.x
		let dy = target.y - origin.y
		let segLen = hypot(dx, dy)
		guard segLen > 1e-12 else { return nil }
		let ux = dx / segLen
		let uy = dy / segLen
		let fx = origin.x - center.x
		let fy = origin.y - center.y
		let halfB = fx * ux + fy * uy
		let c = fx * fx + fy * fy - radius * radius
		let disc = halfB * halfB - c
		guard disc >= 0 else { return nil }
		let sqrtDisc = sqrt(disc)
		let candidates = [-halfB - sqrtDisc, -halfB + sqrtDisc].filter { $0 > 1e-12 }
		guard let bestT = candidates.min(by: { abs($0 - segLen) < abs($1 - segLen) }) else {
			return nil
		}
		let hit = OSMPoint(x: origin.x + bestT * ux, y: origin.y + bestT * uy)
		guard hypot(hit.x - target.x, hit.y - target.y) <= 1.5 * radius else {
			return nil
		}
		return hit
	}

	private static func radialProjection(of pt: OSMPoint, onto center: OSMPoint, radius: Double) -> OSMPoint {
		let dx = pt.x - center.x
		let dy = pt.y - center.y
		let len = hypot(dx, dy)
		guard len > 1e-15 else {
			return OSMPoint(x: center.x, y: center.y + radius)
		}
		return OSMPoint(x: center.x + dx / len * radius, y: center.y + dy / len * radius)
	}

	private func deduplicatedNodes(for way: OsmWay) -> [OsmNode] {
		var seen = Set<OsmIdentifier>()
		var unique: [OsmNode] = []
		for node in way.nodes.dropLast() {
			if seen.insert(node.ident).inserted {
				unique.append(node)
			}
		}
		return unique
	}

	private func circularizeGeometry(for way: OsmWay) -> CircularizeGeometry? {
		guard way.isClosed(), way.nodes.count >= 4 else {
			return nil
		}
		let nodes = deduplicatedNodes(for: way)
		guard nodes.count >= 3 else {
			return nil
		}
		let points = nodes.map(Self.mercatorPoint(for:))

		let center: OSMPoint
		let radius: Double
		if points.count == 3, let circum = Self.circumcircle(of: points[0], points[1], points[2]) {
			center = circum.center
			radius = circum.radius
		} else {
			let centerLatLon = way.centerPoint()
			center = OSMPoint(x: centerLatLon.lon, y: lat2latp(centerLatLon.lat))
			let sumR = points.reduce(0.0) { $0 + hypot($1.x - center.x, $1.y - center.y) }
			radius = sumR / Double(points.count)
		}
		guard radius > 0 else {
			return nil
		}

		// Determine winding direction via signed Mercator area (more reliable than bearing sums
		// when points are concave or close to the center).
		var signedArea2 = 0.0
		for i in points.indices {
			let a = points[i]
			let b = points[(i + 1) % points.count]
			signedArea2 += a.x * b.y - b.x * a.y
		}
		let bearings = points.map { Self.compassBearing(from: center, to: $0) }
		let dir: Double
		if abs(signedArea2) > 1e-18 {
			// Positive area = CCW (bearing decreases -> -1); negative = CW (bearing increases -> +1).
			dir = signedArea2 < 0 ? 1.0 : -1.0
		} else {
			let deltas = bearings.indices.map { i -> Double in
				var d = bearings[(i + 1) % bearings.count] - bearings[i]
				if d > 180 { d -= 360 } else if d <= -180 { d += 360 }
				return d
			}
			dir = deltas.reduce(0, +) >= 0 ? 1.0 : -1.0
		}

		let centerLatLon = Self.latLon(forMercator: center)
		let radiusMeters = GreatCircleDistance(
			centerLatLon,
			Self.latLon(forMercator: OSMPoint(x: center.x, y: center.y + radius)))
		let minNodeCount = max(6, Int(ceil(6.0 * sqrt(radiusMeters))))

		// Detect whether the way is already a single-loop circle within a 1% radial tolerance.
		var isAlreadyCircular = nodes.count >= 6
		if isAlreadyCircular {
			let radialTolerance = max(1e-9, radius * 0.01)
			for pt in points {
				if abs(hypot(pt.x - center.x, pt.y - center.y) - radius) > radialTolerance {
					isAlreadyCircular = false
					break
				}
			}
		}
		if isAlreadyCircular {
			var totalStep = 0.0
			for i in bearings.indices {
				let step = Self.angularOffset(from: bearings[i], to: bearings[(i + 1) % bearings.count], dir: dir)
				if step <= 1e-6 {
					isAlreadyCircular = false
					break
				}
				totalStep += step
			}
			if abs(totalStep - 360.0) > 1e-2 {
				isAlreadyCircular = false
			}
		}

		return CircularizeGeometry(
			uniqueNodes: nodes,
			center: center,
			radius: radius,
			dir: dir,
			minNodeCount: minNodeCount,
			isAlreadyCircular: isAlreadyCircular)
	}

	func minimumCircularizeNodeCount(for way: OsmWay) -> Int {
		return circularizeGeometry(for: way)?.minNodeCount ?? 6
	}

	func isWayCircular(_ way: OsmWay) -> Bool {
		return circularizeGeometry(for: way)?.isAlreadyCircular ?? false
	}

	func canCircularizeWay(_ way: OsmWay, nodeCount: Int) throws -> EditAction {
		guard let geom = circularizeGeometry(for: way) else {
			throw EditError.text(NSLocalizedString("Requires a closed way with at least 3 nodes", comment: ""))
		}
		let nodes = geom.uniqueNodes
		let center = geom.center
		let radius = geom.radius
		let dir = geom.dir

		var targetNodeCount = max(nodeCount, geom.minNodeCount)
		// Calling circularize a second time on an already-circular way with the same count doubles it.
		if geom.isAlreadyCircular, targetNodeCount == nodes.count {
			targetNodeCount = min(1999, nodes.count * 2)
		}
		targetNodeCount = min(1999, targetNodeCount)

		struct CircleAnchor {
			let node: OsmNode?
			let point: OSMPoint
			let bearing: Double
			let splitFromWay: OsmWay?
			let splitIndex: Int?
		}

		func isProtected(_ node: OsmNode) -> Bool {
			node.wayCount > 1 || node.hasInterestingTags() || !node.parentRelations.isEmpty
		}

		var anchors: [CircleAnchor] = []
		var unpinnedPool: [OsmNode] = []

		for node in nodes {
			guard isProtected(node) else {
				unpinnedPool.append(node)
				continue
			}

			let nodePt = Self.mercatorPoint(for: node)
			let otherWays = waysContaining(node).filter { $0 !== way }

			// Collect clean endpoint rays from connected open ways.
			var endpointRays: [(way: OsmWay, index: Int, neighbor: OSMPoint)] = []
			var interiorWay: (prev: OSMPoint, next: OSMPoint)?
			var hasComplexConnection = false

			for otherWay in otherWays {
				let matches = otherWay.nodes.indices.filter { otherWay.nodes[$0] === node }
				if !otherWay.isClosed(), matches.count == 1, otherWay.nodes.count >= 2 {
					let idx = matches[0]
					if idx == 0 {
						endpointRays.append((otherWay, 0, Self.mercatorPoint(for: otherWay.nodes[1])))
					} else if idx == otherWay.nodes.count - 1 {
						endpointRays.append((otherWay, idx, Self.mercatorPoint(for: otherWay.nodes[idx - 1])))
					} else {
						let prevPt = Self.mercatorPoint(for: otherWay.nodes[idx - 1])
						let nextPt = Self.mercatorPoint(for: otherWay.nodes[idx + 1])
						if interiorWay == nil {
							interiorWay = (prevPt, nextPt)
						} else {
							hasComplexConnection = true
						}
					}
				} else {
					hasComplexConnection = true
				}
			}

			let fallbackPt = Self.radialProjection(of: nodePt, onto: center, radius: radius)

			if endpointRays.count == 1 && interiorWay == nil && !hasComplexConnection {
				let pt = Self.intersectRayWithCircle(
					from: endpointRays[0].neighbor,
					through: nodePt,
					center: center,
					radius: radius) ?? fallbackPt
				anchors.append(CircleAnchor(
					node: node,
					point: pt,
					bearing: Self.compassBearing(from: center, to: pt),
					splitFromWay: nil,
					splitIndex: nil))
			} else if endpointRays.count >= 2 && interiorWay == nil && !hasComplexConnection
				&& !node.hasInterestingTags() && node.parentRelations.isEmpty
			{
				// Multiple open ways terminate at this untagged junction: place each way's
				// endpoint on the circle boundary along its own bearing.
				var placedPoints: [OSMPoint] = []
				let mergeDist = max(1e-8, radius * 0.01)
				for (i, ray) in endpointRays.enumerated() {
					let pt = Self.intersectRayWithCircle(
						from: ray.neighbor,
						through: nodePt,
						center: center,
						radius: radius) ?? fallbackPt
					if i == 0 {
						placedPoints.append(pt)
						anchors.append(CircleAnchor(
							node: node,
							point: pt,
							bearing: Self.compassBearing(from: center, to: pt),
							splitFromWay: nil,
							splitIndex: nil))
					} else if placedPoints.contains(where: { hypot($0.x - pt.x, $0.y - pt.y) < mergeDist }) {
						// Intersection coincides with an already-placed junction node; keep shared.
						continue
					} else {
						placedPoints.append(pt)
						anchors.append(CircleAnchor(
							node: nil,
							point: pt,
							bearing: Self.compassBearing(from: center, to: pt),
							splitFromWay: ray.way,
							splitIndex: ray.index))
					}
				}
			} else if let interior = interiorWay, endpointRays.isEmpty, !hasComplexConnection {
				// Way passes through the node: if one neighbor is inside and one outside,
				// intersect the straight segment between them with the circle.
				let dPrev = hypot(interior.prev.x - center.x, interior.prev.y - center.y)
				let dNext = hypot(interior.next.x - center.x, interior.next.y - center.y)
				let pt: OSMPoint
				if (dPrev < radius) != (dNext < radius) {
					let insidePt = dPrev < radius ? interior.prev : interior.next
					let outsidePt = dPrev < radius ? interior.next : interior.prev
					pt = Self.intersectRayWithCircle(
						from: insidePt,
						through: outsidePt,
						center: center,
						radius: radius) ?? fallbackPt
				} else {
					pt = fallbackPt
				}
				anchors.append(CircleAnchor(
					node: node,
					point: pt,
					bearing: Self.compassBearing(from: center, to: pt),
					splitFromWay: nil,
					splitIndex: nil))
			} else {
				anchors.append(CircleAnchor(
					node: node,
					point: fallbackPt,
					bearing: Self.compassBearing(from: center, to: fallbackPt),
					splitFromWay: nil,
					splitIndex: nil))
			}
		}

		if anchors.count > targetNodeCount {
			throw EditError.text(String.localizedStringWithFormat(
				NSLocalizedString("The way has too many nodes that can't be removed.", comment: ""),
				anchors.count, targetNodeCount))
		}

		let startBearing = Self.compassBearing(from: center, to: Self.mercatorPoint(for: nodes[0]))

		return { [self] in
			registerUndoCommentString(NSLocalizedString("Make Circular", comment: "Edit action"))

			func circleLatLon(atBearing degrees: Double) -> LatLon {
				let rad = degrees * .pi / 180.0
				return Self.latLon(forMercator: OSMPoint(
					x: center.x + sin(rad) * radius,
					y: center.y + cos(rad) * radius))
			}

			var finalUniqueNodes: [OsmNode] = []

			if anchors.isEmpty {
				// No protected nodes: distribute all nodes evenly in a single 2π loop.
				let sortedPool = [nodes[0]] + nodes.dropFirst().sorted { a, b in
					let oa = Self.angularOffset(
						from: startBearing,
						to: Self.compassBearing(from: center, to: Self.mercatorPoint(for: a)),
						dir: dir)
					let ob = Self.angularOffset(
						from: startBearing,
						to: Self.compassBearing(from: center, to: Self.mercatorPoint(for: b)),
						dir: dir)
					return oa < ob
				}
				let step = dir * 360.0 / Double(targetNodeCount)
				for slot in 0..<targetNodeCount {
					let loc = circleLatLon(atBearing: startBearing + Double(slot) * step)
					if slot < sortedPool.count {
						setLatLon(loc, forNode: sortedPool[slot])
						finalUniqueNodes.append(sortedPool[slot])
					} else {
						finalUniqueNodes.append(createNode(atLocation: loc))
					}
				}
			} else {
				// Sort anchors monotonically in winding direction so the loop always spans exactly 2π.
				let sortedAnchors = anchors.sorted { a, b in
					Self.angularOffset(from: startBearing, to: a.bearing, dir: dir) <
						Self.angularOffset(from: startBearing, to: b.bearing, dir: dir)
				}

				// Compute arc spans between consecutive anchors.
				var arcSpans: [Double] = []
				if sortedAnchors.count == 1 {
					arcSpans = [360.0]
				} else {
					for m in sortedAnchors.indices {
						let nextM = (m + 1) % sortedAnchors.count
						let span = Self.angularOffset(
							from: sortedAnchors[m].bearing,
							to: sortedAnchors[nextM].bearing,
							dir: dir)
						arcSpans.append(span)
					}
				}

				// Subdivide each arc evenly; anchors closer than targetStep get 0 interior nodes.
				let targetStep = 360.0 / Double(targetNodeCount)
				var segments = arcSpans.map { span -> Int in
					if span <= targetStep {
						return 1
					}
					return max(1, Int(round(span / targetStep)))
				}

				// Enforce minimum node count and OSM 1999 unique-node ceiling.
				var totalNodes = segments.reduce(0, +)
				while totalNodes < geom.minNodeCount {
					guard let best = arcSpans.indices.max(by: {
						arcSpans[$0] / Double(segments[$0]) < arcSpans[$1] / Double(segments[$1])
					}) else { break }
					segments[best] += 1
					totalNodes += 1
				}
				while totalNodes > 1999 {
					guard let smallest = arcSpans.indices.filter({ segments[$0] > 1 }).min(by: {
						arcSpans[$0] / Double(segments[$0]) < arcSpans[$1] / Double(segments[$1])
					}) else { break }
					segments[smallest] -= 1
					totalNodes -= 1
				}

				let refBearing = sortedAnchors[0].bearing
				let sortedUnpinned = unpinnedPool.sorted { a, b in
					let oa = Self.angularOffset(
						from: refBearing,
						to: Self.compassBearing(from: center, to: Self.mercatorPoint(for: a)),
						dir: dir)
					let ob = Self.angularOffset(
						from: refBearing,
						to: Self.compassBearing(from: center, to: Self.mercatorPoint(for: b)),
						dir: dir)
					return oa < ob
				}
				var unpinnedIndex = 0

				for m in sortedAnchors.indices {
					let anchor = sortedAnchors[m]
					let anchorLoc = Self.latLon(forMercator: anchor.point)
					let anchorNode: OsmNode
					if let existing = anchor.node {
						setLatLon(anchorLoc, forNode: existing)
						anchorNode = existing
					} else {
						let splitNode = createNode(atLocation: anchorLoc)
						if let otherWay = anchor.splitFromWay, let idx = anchor.splitIndex,
						   idx < otherWay.nodes.count
						{
							addNodeUnsafe(splitNode, to: otherWay, at: idx)
							deleteNodeUnsafe(inWay: otherWay, index: idx + 1, preserveNode: false)
						}
						anchorNode = splitNode
					}
					finalUniqueNodes.append(anchorNode)

					let segCount = segments[m]
					if segCount > 1 {
						let arcStep = dir * arcSpans[m] / Double(segCount)
						for s in 1..<segCount {
							let loc = circleLatLon(atBearing: anchor.bearing + Double(s) * arcStep)
							if unpinnedIndex < sortedUnpinned.count {
								let reused = sortedUnpinned[unpinnedIndex]
								unpinnedIndex += 1
								setLatLon(loc, forNode: reused)
								finalUniqueNodes.append(reused)
							} else {
								finalUniqueNodes.append(createNode(atLocation: loc))
							}
						}
					}
				}
			}

			// Rebuild way.nodes in a single closed loop; adding first keeps surviving nodes' wayCount > 0
			// while trailing deletions clean up any removed unpinned nodes and duplicate references.
			let closedNodes = finalUniqueNodes + [finalUniqueNodes[0]]
			for i in closedNodes.indices {
				addNodeUnsafe(closedNodes[i], to: way, at: i)
			}
			while way.nodes.count > closedNodes.count {
				deleteNodeUnsafe(inWay: way, index: way.nodes.count - 1, preserveNode: false)
			}
		}
	}

	// MARK: Duplicate

	private func duplicateNode(_ node: OsmNode, withOffset offset: OSMPoint) -> OsmNode {
		let loc = LatLon(latitude: node.latLon.lat + offset.y,
		                 longitude: node.latLon.lon + offset.x)
		let newNode = createNode(atLocation: loc)
		setTags(node.tags, for: newNode)
		return newNode
	}

	private func duplicateWay(_ way: OsmWay, withOffset offset: OSMPoint) -> OsmWay {
		let newWay = createWay()
		for index in way.nodes.indices {
			let node = way.nodes[index]
			// check if node is a duplicate of previous node
			let prev = way.nodes.firstIndex(where: { $0 == node }) ?? index
			let newNode = prev < index ? newWay.nodes[prev] : duplicateNode(node, withOffset: offset)
			addNodeUnsafe(newNode, to: newWay, at: index)
		}
		setTags(way.tags, for: newWay)
		return newWay
	}

	private func duplicateRelationMultipolygon(_ relation: OsmRelation, withOffset offset: OSMPoint) -> OsmRelation {
		let newRelation = createRelation()
		for member in relation.members {
			if let way = member.obj as? OsmWay {
				let newWay: OsmWay
				if let prev = newRelation.members.first(where: { $0.obj === way }) {
					// way is duplicated and already exists
					newWay = prev.obj as! OsmWay
				} else {
					newWay = duplicateWay(way, withOffset: offset)
				}
				let newMember = OsmMember(obj: newWay, role: member.role)
				undoManager.apply(.addMember(newRelation, newMember, index: newRelation.members.count))
			}
		}
		setTags(relation.tags, for: newRelation)
		return newRelation
	}

	func duplicate(_ object: OsmBaseObject, withOffset offset: OSMPoint) -> OsmBaseObject? {
		let comment = NSLocalizedString("duplicate", comment: "create a duplicate")
		if let node = object as? OsmNode {
			registerUndoCommentString(comment)
			return duplicateNode(node, withOffset: offset)
		} else if let way = object as? OsmWay {
			registerUndoCommentString(comment)
			return duplicateWay(way, withOffset: offset)
		} else if let relation = object as? OsmRelation,
		          relation.isMultipolygon()
		{
			registerUndoCommentString(comment)
			return duplicateRelationMultipolygon(relation, withOffset: offset)
		}
		// a non-multipolygon relation
		return nil
	}

	// MARK: updateMultipolygonRelationRoles

	static let AUTOMATICALLY_ASSIGN_MEMBER_ROLES = false
	func updateMultipolygonRelationRoles(_ relation: OsmRelation) {
		// This code can be called when moving arbitrary nodes, and the risk is too high:
		if !OsmMapData.AUTOMATICALLY_ASSIGN_MEMBER_ROLES || !relation.isMultipolygon() {
			return
		}

		var members = relation.members

		let (loopList, isComplete) = OsmRelation.buildMultipolygonFromMembers(members, repairing: false)
		if !isComplete {
			return
		}

		var innerSet: [OsmMember] = []
		for loop in loopList {
			guard let (path, refPoint) = OsmWay.shapePath(forNodes: loop, forward: true)
			else {
				continue
			}
			for m in 0..<members.count {
				let member = members[m]
				guard let way = member.obj as? OsmWay else { continue }
				if way.nodes.count == 0 {
					continue
				}
				let node = way.nodes.last
				if let node = node {
					if loop.contains(node) {
						// This way is part of the loop being checked against
						continue
					}
				}
				let PATH_SCALING = 0.0
				var pt = MapTransform.mapPoint(forLatLon: node!.latLon)
				pt = Sub(pt, refPoint)
				pt = Mult(pt, PATH_SCALING)
				let isInner = path.contains(CGPoint(pt), using: .winding)
				if isInner {
					innerSet.append(member)
				}
			}
		}
		// update roles if necessary
		var changed = false
		for m in 0..<members.count {
			let member = members[m]
			if let obj = member.obj {
				if innerSet.contains(member) {
					if member.role != "inner" {
						members[m] = OsmMember(obj: obj, role: "inner")
						changed = true
					}
				} else {
					if member.role != "outer" {
						members[m] = OsmMember(obj: obj, role: "outer")
						changed = true
					}
				}
			}
		}
		if changed {
			updateMembersUnsafe(members, in: relation)
		}
	}

	func updateParentMultipolygonRelationRoles(for way: OsmWay) {
		for relation in way.parentRelations {
			// might have moved an inner outside a multipolygon
			updateMultipolygonRelationRoles(relation)
		}
	}
}
