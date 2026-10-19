/* fixture.decompiled.c -- miniature stand-in for tools\out\ghidra\iCan.decompiled.c.
 *
 * tools\ghidra\tests\run-tests.ps1 feeds this file to name-ram-symbols.ps1 so the rewrite
 * rules are checked against the *tracked* inputs (tools\out\ican-fw.literals.csv and
 * tools\out\ican-fw-nametable.csv), i.e. the expectations are fixed by the iCan 4.23 image,
 * not by this fixture:
 *
 *   slot 0x14D58 -> 0x20000000   whole byte, unique            -> NBNIV
 *   slot 0x14D34 -> 0x20000800   whole byte, unique            -> Def
 *   slot 0x151B8 -> 0x200008EC   DATEHEURE/MINUTE/.../ANNEE    -> RAM_000008EC (annotated)
 *   slot 0x00140 -> 0x00026FEC   plain constant, not RAM       -> 0x00026FEC
 *
 * The prose below mentions NBNIV on purpose: the use counts must come from code only, so a
 * regression that counts comments is caught by this fixture.
 */

void fixture_named_cells(void)
{
  int iVar1;
  byte *pbVar2;

  /* NBNIV is the upper limit -- the comment says NBNIV but uses nothing */
  iVar1 = DAT_00014d58;
  iVar1 = iVar1 + DAT_00014d58;
  pbVar2 = (byte *)(iVar1 + DAT_00014d58);
  *DAT_00014d58 = (undefined1)iVar1;
  *DAT_00014d34 = (undefined1)iVar1;
  *DAT_000151b8 = 0x12;
  return (void *)(DAT_00000140 + 0x140);
  (void)pbVar2;
}

