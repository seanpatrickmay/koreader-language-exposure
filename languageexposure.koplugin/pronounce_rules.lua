-- Sound rules for the offline pronunciation hints (pronounce.lua), per language: DATA, keyed by registry code. A
-- language without an entry here, or without an `ipa_file` in the registry, gets no hint.
--   elide:   an elided word before an apostrophe ("l'homme") and the sound it keeps, joined to the next word
--   liaison: words whose final consonant is always heard before a vowel, and that consonant
--   vowel:   what counts as a vowel at the start of the next word (a Lua pattern)
return {
    fr={
        elide={l='l',d='d',j='ʒ',m='m',t='t',s='s',n='n',c='s',qu='k',jusqu='ʒys.k',lorsqu='lɔʁs.k',puisqu='pɥis.k',quoiqu='kwa.k'},
        liaison={les='z',des='z',ces='z',mes='z',tes='z',ses='z',nos='z',vos='z',leurs='z',aux='z',ils='z',elles='z',
            nous='z',vous='z',chez='z',dans='z',['très']='z',deux='z',trois='z',quels='z',quelles='z',
            un='n',on='n',en='n',aucun='n',mon='n',ton='n',son='n',rien='n',bien='n',tout='t',quand='t',petit='t',grand='t'},
        vowel='^[aeiouyàâäéèêëîïôöùûüœæ]',
    },
}
