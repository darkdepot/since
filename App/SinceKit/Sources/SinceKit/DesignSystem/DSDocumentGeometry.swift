import Foundation

/// Summary's signature uses document typography, independently of UI labels.
enum MeetDocumentGeometry {
    struct Footer {
        let topSpacing: CGFloat
        let ruleHeight: CGFloat
        let labelGap: CGFloat
        let labelType: MeetDocumentType
        let rule: CGRect
        let label: CGRect
    }
    static func footer(documentBottom: CGFloat, width: CGFloat) -> Footer {
        let rule = CGRect(x: 0, y: documentBottom + MeetSpace.docFooterTop,
                          width: width, height: MeetBorder.hairline)
        return Footer(topSpacing: MeetSpace.docFooterTop, ruleHeight: rule.height,
            labelGap: MeetSpace.docFooterGap, labelType: MeetType.docLabel, rule: rule,
            label: CGRect(x: 0, y: rule.maxY + MeetSpace.docFooterGap, width: width, height: MeetType.docLabel.lineHeight))
    }
}
