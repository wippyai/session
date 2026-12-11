# Specification Quality Checklist: Tool approval rules, private tools and Attention tools

**Purpose**: Validate specification completeness and quality before proceeding to planning
**Created**: 2026-12-01
**Feature**: [spec.md](../spec.md)

## Content Quality

- [x] No implementation details (languages, frameworks, APIs)
- [x] Focused on user value and business needs
- [x] Written for non-technical stakeholders
- [x] All mandatory sections completed

## Requirement Completeness

- [x] No [NEEDS CLARIFICATION] markers remain
- [x] Requirements are testable and unambiguous
- [x] Success criteria are measurable
- [x] Success criteria are technology-agnostic (no implementation details)
- [x] All acceptance scenarios are defined
- [x] Edge cases are identified
- [x] Scope is clearly bounded
- [x] Dependencies and assumptions identified

## Feature Readiness

- [x] All functional requirements have clear acceptance criteria
- [x] User scenarios cover primary flows
- [x] Feature meets measurable outcomes defined in Success Criteria
- [x] No implementation details leak into specification

## Notes

- FR-028 resolved on 2026-12-01: strict. The default `attention: {}` counts as off. Story 7 scenarios 8 and 9, one edge case and one assumption were added for it.
- FR-029 resolved on 2026-12-01: a turn keeps its Attention until it ends. Losses that the browser cannot serve still end the affected calls at once. FR-025, Story 7 scenarios 6 and 10, two edge cases, SC-009 and one assumption were changed for it.
- All items pass. The spec is ready for `/speckit-plan`.
- The spec names configuration keys (`require`, `approval`, `tool_approval_enforcement`), tool names and exact log texts. These are the public contract for app authors, so they count as requirements, not implementation details.
- The readers are app authors and the product owner. Terms are defined at the top of the spec.
- FR-015, FR-017 and FR-022 have no story scenario of their own. SC-003, SC-004 and SC-008 test them.
- Out of scope: the own tools of a delegated agent (they run in the workflow engine and do not pass this gate).
- Validation run 1 fixed two defects: the Story 1 test pointed at FR-001 to FR-006 instead of the FR-003 table, and a Story 4 scenario named `approve_all: false` without its `approval` object.
