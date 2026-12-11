import json, pathlib, unittest

ROOT = pathlib.Path(__file__).parents[1]
CATALOG = json.loads((ROOT / 'ui/assets/armory_catalog.json').read_text('utf8'))
REFERENCE = CATALOG['stratagemReference']
LIVE = REFERENCE['live']
UNRELEASED = REFERENCE['unreleased']


class StratagemCatalog(unittest.TestCase):
    def test_reference_identity_and_counts(self):
        self.assertEqual(REFERENCE['gameVersion'], '8.0.0')
        self.assertEqual(REFERENCE['dataBuild'], '26926980')
        self.assertEqual(REFERENCE['schema'], 1)
        self.assertEqual(len(LIVE), 145)
        self.assertEqual(len(UNRELEASED), 2)
        counts = REFERENCE['counts']
        self.assertEqual(counts['live'], len(LIVE))
        self.assertEqual(counts['unreleased'], len(UNRELEASED))
        self.assertEqual(counts['loadoutEligible'], sum(1 for row in LIVE if row['loadoutEligible']))
        self.assertEqual(counts['zhVerified'], sum(1 for row in LIVE if row['zhStatus'] == 'verified'))

    def test_live_rows_match_the_browse_catalog(self):
        browse = {row['id']: row for row in CATALOG['stratagems']}
        self.assertEqual(len(browse), 145)
        self.assertEqual({row['id'] for row in LIVE}, set(browse))
        for row in LIVE:
            original = browse[row['id']]
            self.assertEqual(row['name'], original['name'])
            self.assertEqual(row['zh'], original.get('zh'))
            self.assertIn(row['category'], {
                'backpack', 'resupply', 'eagle', 'orbital', 'emplacement', 'sentry',
                'support', 'vehicle', 'mission', 'event', 'special',
            })
            self.assertIsInstance(row['loadoutEligible'], bool)
            self.assertIn(row['equipChannel'], {'ship', 'mission', 'event'})
            self.assertIn(row['zhStatus'], {'verified', 'unverified', 'missing'})
            self.assertIn(row['codeStatus'], {'confirmed', 'unconfirmed'})
            self.assertTrue(row['name'])
            if row['category'] == 'support':
                self.assertTrue(row['loadoutEligible'])

    def test_ids_are_unique_and_new_entries_are_not_fed_to_unlock_paths(self):
        ids = [row['id'] for row in LIVE]
        self.assertEqual(len(ids), len(set(ids)))
        unlock_ids = set(CATALOG['stratagemLicenses'])
        for section in ('weapons', 'attachments'):
            unlock_ids.update(row['id'] for row in CATALOG[section])
        for rows in CATALOG['progressionItemIds'].values():
            unlock_ids.update(rows)
        for rows in CATALOG['attachmentUnlockIds'].values():
            unlock_ids.update(rows)
        # Live support weapons legitimately appear in both the weapon and the
        # stratagem catalog. Only the reference-only unreleased ids must stay out.
        for row in UNRELEASED:
            if row['id'] is not None:
                self.assertNotIn(row['id'], unlock_ids)

    def test_unreleased_is_separate_and_never_marked_available(self):
        self.assertEqual({row['code'] for row in UNRELEASED}, {'DI-2', 'BOM-30'})
        live_ids = {row['id'] for row in LIVE}
        for row in UNRELEASED:
            self.assertEqual(row['availability'], 'unreleased')
            self.assertFalse(row['loadoutEligible'])
            self.assertEqual(row['releaseDate'], '2026-12-15')
            self.assertIn(row['idStatus'], {'datamined', 'unmapped'})
            self.assertNotIn(row['id'], live_ids)
            self.assertNotIn(row['id'], CATALOG['stratagemLicenses'])
            if row['id'] is not None:
                self.assertIsInstance(row['id'], int)
        self.assertIsNone(next(row for row in UNRELEASED if row['code'] == 'BOM-30')['id'])

    def test_unlock_all_reads_catalogued_permits_only(self):
        backend = (ROOT / 'backend/src/main.rs').read_text('utf8')
        proxy = (ROOT / 'proxy/war_status_addon.py').read_text('utf8')
        self.assertIn('stratagemLicenses', backend)
        self.assertIn('unlockAllStratagems', proxy)
        self.assertNotIn('stratagemReference', proxy)
        self.assertIn('CPV_ARMORY_STRATAGEMS', backend)
        licenses = set(CATALOG['stratagemLicenses'])
        for row in UNRELEASED:
            if row['id'] is not None:
                self.assertNotIn(row['id'], licenses)


if __name__ == '__main__':
    unittest.main()
