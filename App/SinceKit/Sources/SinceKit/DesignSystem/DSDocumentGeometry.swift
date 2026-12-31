import Foundation

/// Summary's signature uses document typography, independently of UI labels.
enum DSDocumentGeometry {
    struct Footer {
        let topSpacing: CGFloat
        let ruleHeight: CGFloat
        let labelGap: CGFloat
        let labelType: DSDocumentType
        let rule: CGRect
        let label: CGRect
    }
    static func footer(documentBottom: CGFloat, width: CGFloat) -> Footer {
        let rule = CGRect(x: 0, y: documentBottom + DSSpace.docFooterTop,
                          width: width, height: DSBorder.hairline)
        return Footer(topSpacing: DSSpace.docFooterTop, ruleHeight: rule.height,
            labelGap: DSSpace.docFooterGap, labelType: DSType.docLabel, rule: rule,
            label: CGRect(x: 0, y: rule.maxY + DSSpace.docFooterGap, width: width, height: DSType.docLabel.lineHeight))
    }
}
