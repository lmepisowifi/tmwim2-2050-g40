/* SPDX-License-Identifier: AGPL-3.0-or-later
 * Program start for a build without the compiler's own start files: main() through the C library's __libc_start_main. */
	.text
	.abicalls
	.globl	__start
	.ent	__start
__start:
	.set	noreorder
	bal	1f
	move	$fp, $0
1:	.cpload	$31
	move	$31, $0
	lw	$a1, 0($sp)
	addiu	$a2, $sp, 4
	move	$t1, $sp
	li	$t0, -8
	and	$sp, $sp, $t0
	addiu	$sp, $sp, -32
	la	$a0, main
	move	$a3, $0
	la	$t9, __libc_start_main
	sw	$0, 16($sp)
	sw	$v0, 20($sp)
	jalr	$t9
	sw	$t1, 24($sp)
	break
	nop
	.end	__start
	.section .note.GNU-stack,"",@progbits
