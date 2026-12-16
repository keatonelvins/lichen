#if DEBUG
import LichenCore
import LichenShared

func makePreviewModel(route: Route? = nil, openPalette: Bool = false) -> AppModel {
	let db = try! LichenDatabase.inMemory()
	let model = AppModel(database: db, keychain: KeychainStore(service: "com.keatonelvins.lichen.preview"))
	let n1 = Note(
		id: "PREV_N1",
		slug: "quiet-software",
		space: .note,
		title: "Quiet Software",
		body: "Everything you write is pure, uniform plain text.\n\nNo cards, no borders, no badges, no spinners.",
		rev: 1,
		updatedAt: "2026-12-03T18:00:00.000Z"
	)
	let n2 = Note(
		id: "PREV_N2",
		slug: "reading-slowly",
		space: .note,
		title: "Notes on Reading Slowly",
		body: "The screen should feel like an unhurried sheet of paper.\n\nWhen nothing is wrong, sync is completely invisible.",
		rev: 2,
		updatedAt: "2026-12-02T14:00:00.000Z"
	)
	let cut = Note(
		id: "PREV_C1",
		slug: "on-craft",
		space: .cut,
		title: "Tools That Get Out of the Way",
		body: "Good software respects attention in HTML and CSS.\n\n- Keep one rhythm\n- Subtract chrome\n\n> Restraint is not the absence of capability, it is the absence of friction.\n\nKeep the surface calm so the words carry all the weight.",
		sourceURL: "https://example.org/essays/tools-that-get-out-of-the-way",
		author: "Jane Doe",
		publishedAt: "2026-11-28T12:00:00.000Z",
		rev: 3,
		updatedAt: "2026-12-01T09:00:00.000Z"
	)
	for n in [n1, n2, cut] {
		_ = try? db.saveLocalNote(
			n,
			patch: NotePatch(id: n.id, space: n.space, slug: n.slug, title: n.title, body: n.body)
		)
	}
	model.reloadLocalData()
	if let route { model.navigate(to: route) }
	if openPalette { model.openPalette() }
	return model
}
#endif
